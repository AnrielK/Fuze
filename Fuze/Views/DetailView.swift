import SwiftUI

struct DetailView: View {
    @Environment(AddonStore.self) private var store
    @Environment(WatchStore.self) private var watch
    @Environment(TMDBSettings.self) private var tmdb
    @Environment(WatchlistStore.self) private var watchlist
    @Environment(\.openURL) private var openURL
    let item: MetaPreview

    @State private var meta: MetaDetail?
    @State private var loaded = false
    /// Hlavička má finální údaje (addon i TMDB); do té doby se nemění obrázek ani text.
    @State private var headerReady = false
    @State private var info: TMDBInfo?
    @State private var episodes: [Int: [Int: TMDBEpisode]] = [:]
    @State private var tmdbError: String?
    @State private var season: Int?
    @State private var showingOverview = false
    /// U podobných titulů z TMDB se ID převede na IMDb, se kterým pracují addony.
    @State private var resolved: MetaPreview?
    @State private var providers: TMDBProviders?
    @State private var collection: (name: String, parts: [MetaPreview])?
    @State private var shuffled: PlaybackContext?
    /// Vybraný druh videí a profese lidí (prázdné = výchozí).
    @State private var videoType = ""
    @State private var department = "Acting"

    private var videos: [MetaDetail.Video] { meta?.videos?.compactMap(\.value) ?? [] }
    /// Speciály (řada 0) až na konec.
    private var seasons: [Int] {
        Set(videos.map { $0.season ?? 0 }).sorted { ($0 == 0 ? Int.max : $0) < ($1 == 0 ? Int.max : $1) }
    }
    private var current: MetaPreview { resolved ?? item }
    private var isSeries: Bool { current.type == "series" && !videos.isEmpty }
    /// Bez TMDB se použijí údaje, které posílá addon (např. Cinemeta).
    /// Nastavení → Metadata: s vypnutým doplňováním se druhý zdroj nepoužije vůbec
    /// (SCC jako hlavní → TMDB se ani nedotazuje; TMDB jako hlavní → z doplňku jen díly a zdroje).
    private var usesTMDB: Bool {
        MetadataPreferences.primary(for: item.type) == .tmdb || MetadataPreferences.fallback(for: item.type)
    }
    private var usesAddon: Bool {
        MetadataPreferences.primary(for: item.type) == .addon || MetadataPreferences.fallback(for: item.type)
    }

    private var primaryIsAddon: Bool { MetadataPreferences.primary(for: item.type) == .addon }

    /// Hlavní zdroj první, druhý (když je povolený) doplní, co v prvním chybí.
    private func merge<T>(_ tmdbList: [T], _ sccList: [T], key: (T) -> String) -> [T] {
        let first = primaryIsAddon ? sccList : tmdbList
        let second = primaryIsAddon ? tmdbList : sccList
        let keys = Set(first.map(key))
        return first + second.filter { !keys.contains(key($0)) }
    }

    // MARK: Videa

    /// Videa ze SCC: `trailers` s druhem (scc-api), jinak Stremio `trailerStreams`.
    private var sccVideos: [TMDBVideo] {
        guard usesAddon, let meta else { return [] }
        let typed = (meta.trailers ?? []).compactMap(\.value).map {
            let type = TMDBVideo.normalized($0.type)
            return TMDBVideo(key: $0.key, name: $0.name ?? TMDBVideo.typeTitle(type), type: type)
        }
        if !typed.isEmpty { return typed }
        return (meta.trailerStreams ?? []).compactMap(\.value).map { TMDBVideo(key: $0.ytId, name: $0.title ?? "Trailer") }
    }

    private var allVideos: [TMDBVideo] {
        merge(usesTMDB ? info?.trailers ?? [] : [], sccVideos, key: \.key)
    }

    private var videoTypes: [String] {
        var seen = Set<String>()
        return allVideos.map(\.type).filter { seen.insert($0).inserted }
            .sorted { (TMDBVideo.typeOrder.firstIndex(of: $0) ?? 99) < (TMDBVideo.typeOrder.firstIndex(of: $1) ?? 99) }
    }

    /// Výchozí druh: trailery, když jsou, jinak vše.
    private var currentVideoType: String {
        if videoType == "all" || videoTypes.contains(videoType) { return videoType }
        return videoTypes.contains("Trailer") ? "Trailer" : "all"
    }

    private var videoOptions: [(id: String, title: String)] {
        [("all", "Vše")] + videoTypes.map { ($0, TMDBVideo.typeTitle($0)) }
    }

    private var shownVideos: [TMDBVideo] {
        currentVideoType == "all" ? allVideos : allVideos.filter { $0.type == currentVideoType }
    }

    // MARK: Lidé

    /// Lidé ze SCC: herci s fotkou a rolí (`app_extras`), jinak jména; režie a scénář.
    private var sccPeople: [TMDBPerson] {
        guard usesAddon, let meta else { return [] }
        let canOpen = tmdb.client != nil
        var list: [TMDBPerson] = meta.people.enumerated().map { index, person in
            TMDBPerson(id: person.tmdbId ?? -(index + 1), name: person.name, role: person.character,
                       photo: person.photo.flatMap(URL.init(string:)), linked: canOpen && person.tmdbId != nil)
        }
        if list.isEmpty {
            list = (meta.cast ?? []).enumerated().map {
                TMDBPerson(id: -($0.offset + 1), name: $0.element, role: nil, photo: nil, linked: false)
            }
        }
        list += (meta.director ?? []).enumerated().map {
            TMDBPerson(id: -(1000 + $0.offset), name: $0.element, role: "Režie", photo: nil, department: "Directing", linked: false)
        }
        list += (meta.writer ?? []).enumerated().map {
            TMDBPerson(id: -(2000 + $0.offset), name: $0.element, role: "Scénář", photo: nil, department: "Writing", linked: false)
        }
        return list
    }

    private var people: [TMDBPerson] {
        let fromTMDB = usesTMDB ? (info?.cast ?? []) + (info?.crew ?? []) : []
        return merge(fromTMDB, sccPeople) { "\($0.department)|\($0.name.lowercased())" }
    }

    private var departments: [String] {
        var seen = Set<String>()
        return people.map(\.department).filter { seen.insert($0).inserted }
            .sorted { (TMDBPerson.departmentOrder.firstIndex(of: $0) ?? 99) < (TMDBPerson.departmentOrder.firstIndex(of: $1) ?? 99) }
    }

    private var currentDepartment: String {
        departments.contains(department) ? department : (departments.contains("Acting") ? "Acting" : departments.first ?? "Acting")
    }

    private var shownPeople: [TMDBPerson] { people.filter { $0.department == currentDepartment } }

    // MARK: Informace

    /// Údaje ze SCC (tvoje API) pro sekci Informace.
    private var sccAbout: [(String, String)] {
        guard usesAddon, let meta else { return [] }
        var rows: [(String, String)] = []
        if let director = meta.director, !director.isEmpty { rows.append(("Režie", director.joined(separator: ", "))) }
        if let writer = meta.writer, !writer.isEmpty { rows.append(("Scénář", writer.joined(separator: ", "))) }
        if let released = meta.released.flatMap(Self.date) { rows.append(("Premiéra", released)) }
        if let runtime = meta.runtime, !runtime.isEmpty { rows.append(("Délka", runtime)) }
        if let genres = meta.genres, !genres.isEmpty { rows.append(("Žánr", genres.joined(separator: ", "))) }
        if let country = meta.country, !country.isEmpty { rows.append(("Země", country)) }
        if let language = meta.language, !language.isEmpty {
            rows.append(("Jazyk", Locale.current.localizedString(forLanguageCode: language.lowercased())?.capitalized ?? language))
        }
        if let network = meta.network, !network.isEmpty { rows.append(("Studio", network)) }
        if let certification = meta.certification, !certification.isEmpty { rows.append(("Přístupnost", certification)) }
        return rows
    }

    private var about: [(String, String)] {
        merge(usesTMDB ? info?.about ?? [] : [], sccAbout) { $0.0 }
    }

    private static func date(_ text: String) -> String? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        guard let date = formatter.date(from: String(text.prefix(10))) else { return text.isEmpty ? nil : text }
        return date.formatted(.dateTime.day().month(.wide).year())
    }

    private var displayName: String {
        MetadataPreferences.primary(for: current.type) == .addon
            ? meta?.name ?? info?.title ?? current.name
            : info?.title ?? meta?.name ?? current.name
    }

    private var art: Showcase {
        // Dokud se údaje načítají: totéž co na domovské stránce (bez přeskočení obrázku),
        // jinak zástupce s obdélníčky.
        if !headerReady {
            return ArtCache.cached(item, tmdb: !tmdb.credential.isEmpty) ?? .placeholder(current)
        }
        return Showcase.compose(current, meta: meta, info: info)
    }

    /// Náhled s obrázkem pozadí pro řadu Pokračovat ve sledování.
    private var richItem: MetaPreview {
        MetaPreview(id: current.id, type: current.type, name: displayName, poster: current.poster ?? meta?.poster,
                    background: info?.backdrop?.absoluteString ?? meta?.background ?? current.background,
                    releaseInfo: current.releaseInfo)
    }

    private var movieContext: PlaybackContext {
        PlaybackContext(item: richItem, videoID: current.id, title: displayName)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                // Tlačítka a popis leží přímo na spodku obrázku.
                ArtHeader(art: art, height: 640, showOverview: false, compact: true, stretchy: true) {
                    VStack(spacing: 14) {
                        actions.padding(.top, 4)
                        if art.pending {
                            VStack(spacing: 6) {
                                SkeletonLine(width: 320, height: 11)
                                SkeletonLine(width: 250, height: 11)
                            }
                        } else if let overview = art.overview {
                            Text(overview)
                                .font(.footnote)
                                .multilineTextAlignment(.center)
                                .lineLimit(2)
                                .foregroundStyle(.white.opacity(0.9))
                                .contentShape(.rect)
                                .onTapGesture { showingOverview = true }
                                .accessibilityAddTraits(.isButton)
                                .accessibilityHint("Zobrazí celý děj")
                        }
                    }
                }
                if let tmdbError {
                    Text(tmdbError).font(.caption).foregroundStyle(.secondary).padding(.horizontal)
                } else if tmdb.client == nil && loaded && usesTMDB {
                    Label("Obsazení, trailery, komentáře a podobné tituly doplní TMDB. Klíč zadáš v Nastavení.",
                          systemImage: "info.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal)
                }
                if isSeries { episodesSection }
                if !allVideos.isEmpty {
                    PickerSection(options: videoOptions,
                                  selection: Binding(get: { currentVideoType }, set: { videoType = $0 })) {
                        trailerRow(shownVideos)
                    }
                }
                if !people.isEmpty {
                    PickerSection(options: departments.map { ($0, TMDBPerson.departmentTitle($0)) },
                                  selection: Binding(get: { currentDepartment }, set: { department = $0 })) {
                        CastRow(cast: shownPeople)
                    }
                }
                if !about.isEmpty {
                    PlainSection(title: "Informace") { aboutSection(about) }
                }
                if let providers {
                    PlainSection(title: "Kde sledovat?", note: "Data JustWatch přes TMDB") { providerRow(providers) }
                }
                if let reviews = info?.reviews, !reviews.isEmpty {
                    PlainSection(title: "Komentáře", note: "Od uživatelů TMDB") { reviewRow(reviews) }
                }
                if let collection {
                    PlainSection(title: collection.name) {
                        ClassicRow(items: collection.parts.map { WidgetItem(preview: $0) })
                    }
                }
                if let related = info?.related, !related.isEmpty {
                    PlainSection(title: "Podobné") {
                        ClassicRow(items: related.map { WidgetItem(preview: $0) })
                    }
                }
            }
            .padding(.bottom, 32)
        }
        .ignoresSafeArea(edges: .top)
        .scrollEdgeEffectHidden(true, for: .top)
        .background(AmbientBackground(url: art.pending ? nil : art.backdrop ?? art.image))
        .sheet(isPresented: $showingOverview) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text(displayName).font(.headline)
                    if let overview = art.overview { Text(overview).font(.body) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
                .padding(.top, 8)
            }
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
            .presentationBackground { GlassSheetBackground(url: art.image ?? art.backdrop) }
        }
        // V detailu je víc místa bez spodní lišty.
        .toolbar(.hidden, for: .tabBar)
        .navigationBarTitleDisplayMode(.inline)
        // Znovu i po změně zdroje metadat v Nastavení.
        .task(id: "\(tmdb.credential)|\(MetadataPreferences.signature(for: item.type))") { await load() }
        // Zdroje se otevírají jako skleněné okno ve stylu vyhledávání.
        .sheet(item: $shuffled) { context in
            NavigationStack { StreamsView(context: context, modal: true) }
                .presentationDetents([.large])
                .presentationBackground { GlassSheetBackground(url: art.image ?? art.backdrop) }
        }
    }

    // MARK: Akce

    private struct PlayTarget {
        let context: PlaybackContext
        let label: String
        var episode: String?
    }

    /// U seriálu rozkoukaný díl, jinak první nezhlédnutý.
    private var playTarget: PlayTarget? {
        guard isSeries else {
            return PlayTarget(context: movieContext,
                              label: watch.position(for: movieContext) > 0 ? "Pokračovat" : "Přehrát")
        }
        if let entry = watch.entries.first(where: { $0.context.item.id == current.id }) {
            let video = videos.first { $0.id == entry.context.videoID }
            return PlayTarget(context: entry.context, label: "Pokračovat", episode: video.map(code))
        }
        let regular = videos.filter { ($0.season ?? 0) > 0 && $0.isReleased }.sorted { $0.order < $1.order }
        guard let video = regular.first(where: { !watch.isWatched(context(for: $0)) }) ?? regular.first ?? videos.first
        else { return nil }
        return PlayTarget(context: context(for: video), label: "Přehrát", episode: code(video))
    }

    private var actions: some View {
        HStack(spacing: 12) {
            if !loaded {
                ProgressView().frame(maxWidth: .infinity, minHeight: 50)
            } else if let target = playTarget {
                Button {
                    shuffled = target.context
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "play.fill")
                        Text(target.label)
                        if let episode = target.episode { Text(episode).foregroundStyle(.black.opacity(0.45)) }
                    }
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.black)
                        .frame(maxWidth: .infinity, minHeight: 42)
                        .background(.white, in: .rect(cornerRadius: 13))
                }
                .buttonStyle(.plain)
            }
            if loaded {
                let saved = watchlist.contains(richItem)
                Button {
                    watchlist.toggle(richItem)
                } label: {
                    SquareIcon(symbol: saved ? "bookmark.fill" : "bookmark")
                }
                .buttonStyle(.plain)
                .accessibilityLabel(saved ? "Odebrat z Mého seznamu" : "Přidat do Mého seznamu")
            }
            if loaded && isSeries {
                let regular = videos.filter { ($0.season ?? 0) > 0 && $0.isReleased }
                Button {
                    shuffled = regular.randomElement().map { context(for: $0) }
                } label: {
                    SquareIcon(symbol: "shuffle")
                }
                .buttonStyle(.plain)
                .disabled(regular.isEmpty)
                .accessibilityLabel("Náhodný díl")
            }
            if loaded && !isSeries {
                let seen = watch.isWatched(movieContext)
                Button {
                    watch.setWatched(!seen, movieContext)
                } label: {
                    SquareIcon(symbol: seen ? "eye.fill" : "eye")
                }
                .buttonStyle(.plain)
                .accessibilityLabel(seen ? "Označit jako nezhlédnuté" : "Označit jako zhlédnuté")
            }
        }
    }

    // MARK: Epizody

    private func code(_ video: MetaDetail.Video) -> String {
        String(format: "S%02dE%02d", video.season ?? 0, video.episode ?? video.number ?? 0)
    }

    private func seasonName(_ number: Int) -> String {
        number == 0 ? "Speciály" : "\(number). série"
    }

    private func context(for video: MetaDetail.Video) -> PlaybackContext {
        PlaybackContext(item: richItem, videoID: video.id, title: "\(displayName) · \(episodeTitle(video))",
                        season: video.season, episode: video.episode ?? video.number)
    }

    private func episodeTitle(_ video: MetaDetail.Video) -> String {
        let number = video.episode ?? video.number ?? 0
        return episodes[video.season ?? 0]?[number]?.name.map { "\(number). \($0)" } ?? video.label
    }

    private var episodesSection: some View {
        let current = season ?? seasons.first(where: { $0 > 0 }) ?? seasons.first ?? 0
        let list = videos.filter { ($0.season ?? 0) == current }.sorted { $0.order < $1.order }
        return VStack(alignment: .leading, spacing: 14) {
            Menu {
                Picker("Série", selection: Binding(get: { current }, set: { season = $0 })) {
                    ForEach(seasons, id: \.self) { Text(seasonName($0)).tag($0) }
                }
            } label: {
                PillLabel(title: seasonName(current), wide: true)
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .padding(.horizontal)

            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    LazyHStack(alignment: .top, spacing: 14) {
                        ForEach(list, id: \.self) { episodeCard($0).id($0.id) }
                    }
                    .scrollTargetLayout()
                }
                .scrollIndicators(.hidden)
                .scrollTargetBehavior(.viewAligned)
                .contentMargins(.horizontal, 16, for: .scrollContent)
                // Posune na první nezhlédnutý díl série.
                .task(id: current) {
                    if let next = list.first(where: { !watch.isWatched(context(for: $0)) }), next != list.first {
                        proxy.scrollTo(next.id, anchor: .leading)
                    }
                }
            }
        }
    }

    private func episodeCard(_ video: MetaDetail.Video) -> some View {
        let context = context(for: video)
        let seen = watch.isWatched(context)
        let number = video.episode ?? video.number ?? 0
        let extra = episodes[video.season ?? 0]?[number]
        let meta = [extra?.airDate?.formatted(date: .numeric, time: .omitted),
                    extra?.runtime.map { "\($0) min" }].compactMap { $0 }
        return Button {
            shuffled = context
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                FramedImage(url: extra?.still ?? video.thumbnail.flatMap(URL.init(string:)), ratio: 16 / 9, corner: 14)
                    .overlay(alignment: .topLeading) {
                        Image(systemName: seen ? "checkmark.circle.fill" : "circle.dashed")
                            .font(.title3)
                            .foregroundStyle(seen ? AnyShapeStyle(.green) : AnyShapeStyle(.white))
                            .padding(6)
                            .background(.black.opacity(0.35), in: .circle)
                            .padding(8)
                            .accessibilityLabel(seen ? "Zhlédnuto" : "Nezhlédnuto")
                    }
                Text("Epizoda \(number)").font(.caption).foregroundStyle(.secondary).padding(.top, 4)
                Text(extra?.name ?? video.title ?? video.name ?? "Epizoda \(number)")
                    .font(.subheadline.weight(.semibold)).lineLimit(1)
                if let overview = extra?.overview ?? video.overview {
                    Text(overview).font(.caption).foregroundStyle(.secondary).lineLimit(3)
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                }
                if !meta.isEmpty {
                    Text(meta.joined(separator: " • ")).font(.caption2).foregroundStyle(.secondary)
                }
            }
            .frame(width: 280)
            .opacity(seen ? 0.75 : 1)
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button(seen ? "Označit jako nezhlédnuté" : "Označit jako zhlédnuté",
                   systemImage: seen ? "eye.slash" : "eye") {
                watch.setWatched(!seen, context)
            }
        }
    }

    // MARK: Trailery, kde sledovat, recenze

    private func trailerRow(_ trailers: [TMDBVideo]) -> some View {
        ScrollView(.horizontal) {
            LazyHStack(alignment: .top, spacing: 14) {
                ForEach(trailers) { video in
                    Button {
                        if let url = video.url { openURL(url) }
                    } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            FramedImage(url: video.thumbnail, ratio: 16 / 9, corner: 16)
                                .overlay { Image(systemName: "play.fill").font(.largeTitle).shadow(radius: 6) }
                            Text(video.name).font(.subheadline.weight(.semibold)).lineLimit(1)
                        }
                        .frame(width: 280)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .scrollIndicators(.hidden)
        .contentMargins(.horizontal, 16, for: .scrollContent)
    }

    private func providerRow(_ providers: TMDBProviders) -> some View {
        ScrollView(.horizontal) {
            LazyHStack(alignment: .top, spacing: 14) {
                ForEach(providers.entries) { provider in
                    Button {
                        if let link = providers.link { openURL(link) }
                    } label: {
                        VStack(spacing: 4) {
                            FramedImage(url: provider.logo, ratio: 1, corner: 16).frame(width: 72)
                            Text(provider.name).font(.caption).lineLimit(1)
                            Text(provider.kind).font(.caption2).foregroundStyle(.secondary)
                        }
                        .frame(width: 80)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .scrollIndicators(.hidden)
        .contentMargins(.horizontal, 16, for: .scrollContent)
    }

    private func reviewRow(_ reviews: [TMDBReview]) -> some View {
        ScrollView(.horizontal) {
            LazyHStack(alignment: .top, spacing: 14) {
                ForEach(reviews) { review in
                    VStack(alignment: .leading, spacing: 10) {
                        Text(review.content).font(.subheadline).lineLimit(5)
                        Spacer(minLength: 0)
                        Divider()
                        HStack {
                            Text(review.author).font(.caption.weight(.semibold)).lineLimit(1)
                            Spacer()
                            if let date = review.date {
                                Text(date, format: .relative(presentation: .named)).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(16)
                    .frame(width: 290, height: 190, alignment: .topLeading)
                    .background(.white.opacity(0.05), in: .rect(cornerRadius: 20))
                    .overlay(RoundedRectangle(cornerRadius: 20).stroke(.white.opacity(0.08)))
                }
            }
        }
        .scrollIndicators(.hidden)
        .contentMargins(.horizontal, 16, for: .scrollContent)
    }

    // MARK: Informace

    private func aboutSection(_ rows: [(String, String)]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(spacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                    if index > 0 { Divider() }
                    LabeledContent(row.0, value: row.1)
                        .font(.subheadline)
                        .padding(.vertical, 10)
                }
            }
        }
        .padding(.horizontal)
    }

    /// TMDB jen doplňuje údaje z addonu; bez klíče nebo při chybě zůstává původní obsah.
    private func load() async {
        tmdbError = nil
        episodes = [:]
        providers = nil
        collection = nil
        let fromTMDB = item.id.hasPrefix("tmdb:")
        // Addon první: jeho metadata často nesou IMDb ID pro dohledání v TMDB.
        if !loaded && !fromTMDB {
            meta = await store.meta(type: item.type, id: item.id)
            loaded = true
        }
        let client = usesTMDB ? tmdb.client : nil
        if !usesTMDB { info = nil }
        var found: TMDBInfo?
        if let client {
            let lookup = fromTMDB ? item.id : (TMDBClient.imdbID(in: item.id) ?? meta?.imdbID ?? item.id)
            do {
                found = try await client.info(id: lookup, type: item.type, name: meta?.name ?? item.name, year: item.year)
            } catch {
                if Task.isCancelled { return }
                tmdbError = "TMDB: \(error.localizedDescription)"
            }
        }
        info = found
        if !loaded {
            if let imdb = found?.imdbID {
                resolved = MetaPreview(id: imdb, type: item.type, name: item.name, poster: item.poster,
                                       background: item.background, releaseInfo: item.releaseInfo)
            }
            meta = await store.meta(type: current.type, id: current.id)
            loaded = true
        }
        headerReady = true
        guard let client, let found else { return }
        providers = try? await client.providers(found.id, series: found.isSeries)
        if let id = found.collectionID, let result = try? await client.collection(id), result.parts.count > 1 {
            collection = result
        }
        guard found.isSeries else { return }
        for number in seasons {
            // Chybějící řada na TMDB nesmí zastavit ostatní.
            if let list = try? await client.season(found.id, number) { episodes[number] = list }
        }
    }
}

private struct SquareIcon: View {
    let symbol: String

    var body: some View {
        Image(systemName: symbol)
            .font(.body.weight(.semibold))
            .foregroundStyle(.black)
            .frame(width: 42, height: 42)
            .background(.white.opacity(0.85), in: .rect(cornerRadius: 13))
    }
}
