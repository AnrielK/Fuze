import SwiftUI

/// Údaje pro velkou hlavičku: z TMDB, jinak z addonu, jinak jen z náhledu katalogu.
struct Showcase {
    let preview: MetaPreview
    var image: URL?
    var logo: URL?
    var title: String
    var overview: String?
    var rating: Double?
    var facts: [String]

    init(preview: MetaPreview) {
        self.preview = preview
        image = (preview.background ?? preview.poster).flatMap(URL.init(string:))
        logo = preview.logo.flatMap(URL.init(string:))
        title = preview.name
        facts = [preview.year].compactMap { $0 }
    }

    mutating func apply(_ meta: MetaDetail) {
        image = meta.background.flatMap(URL.init(string:)) ?? image
        logo = meta.logo.flatMap(URL.init(string:)) ?? logo
        title = meta.name
        overview = meta.description ?? overview
        rating = meta.imdbRating.flatMap(Double.init) ?? rating
        let year = meta.releaseInfo.map { String($0.prefix(4)) } ?? preview.year
        facts = [year, meta.genres?.first, meta.runtime].compactMap { $0 }.filter { !$0.isEmpty }
    }

    mutating func apply(_ info: TMDBInfo) {
        image = info.heroImage ?? image
        logo = info.logo ?? logo
        title = info.title ?? title
        overview = info.overview ?? overview
        rating = info.rating ?? rating
        facts = [info.year, info.genres.first, info.runtimeText].compactMap { $0 }
    }

    @MainActor
    static func load(_ preview: MetaPreview, store: AddonStore, tmdb: TMDBClient?) async -> Showcase {
        var result = Showcase(preview: preview)
        if let tmdb, let info = try? await tmdb.info(id: preview.id, type: preview.type) {
            result.apply(info)
        } else if let meta = await store.meta(type: preview.type, id: preview.id) {
            result.apply(meta)
        }
        return result
    }
}

struct FactsLine: View {
    let rating: Double?
    let facts: [String]

    var body: some View {
        HStack(spacing: 8) {
            if let rating {
                Text(rating.formatted(.number.precision(.fractionLength(1)))).foregroundStyle(.green)
            }
            if !facts.isEmpty { Text(facts.joined(separator: " • ")) }
        }
        .font(.subheadline.weight(.medium))
        .lineLimit(1)
    }
}

struct ArtHeader: View {
    let art: Showcase
    let height: CGFloat
    var showOverview = true

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.clear
                .frame(height: height)
                .overlay {
                    AsyncImage(url: art.image) { $0.resizable().scaledToFill() } placeholder: {
                        Rectangle().fill(.white.opacity(0.05))
                    }
                }
                .clipped()
            LinearGradient(colors: [.clear, Color.fuzeBackground.opacity(0.7), Color.fuzeBackground],
                           startPoint: UnitPoint(x: 0.5, y: 0.45), endPoint: .bottom)
            VStack(spacing: 10) {
                if let logo = art.logo {
                    AsyncImage(url: logo) { $0.resizable().scaledToFit() } placeholder: { title }
                        .frame(maxWidth: 300, maxHeight: 110)
                        .accessibilityLabel(art.title)
                } else {
                    title
                }
                FactsLine(rating: art.rating, facts: art.facts)
                if showOverview, let overview = art.overview {
                    Text(overview)
                        .font(.subheadline)
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .foregroundStyle(.white.opacity(0.85))
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 12)
        }
        .frame(height: height)
        .contentShape(.rect)
    }

    private var title: some View {
        Text(art.title)
            .font(.system(size: 40, weight: .heavy))
            .multilineTextAlignment(.center)
            .lineLimit(2)
            .minimumScaleFactor(0.5)
    }
}

struct PageDots: View {
    let count: Int
    let current: Int

    var body: some View {
        HStack(spacing: 6) {
            ForEach(0..<count, id: \.self) { index in
                Capsule()
                    .fill(index == current ? Color.white : Color.white.opacity(0.35))
                    .frame(width: index == current ? 22 : 7, height: 7)
            }
        }
        .animation(.snappy, value: current)
        .accessibilityHidden(true)
    }
}

struct HeroCarousel: View {
    @Environment(AddonStore.self) private var store
    @Environment(TMDBSettings.self) private var tmdb
    let row: HomeRow

    @State private var items: [Showcase] = []
    @State private var page = 0
    private let height: CGFloat = 580

    var body: some View {
        VStack(spacing: 14) {
            TabView(selection: $page) {
                ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                    NavigationLink(value: item.preview) { ArtHeader(art: item, height: height) }
                        .buttonStyle(.plain)
                        .tag(index)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .frame(height: height)
            .background(Color.white.opacity(items.isEmpty ? 0.04 : 0))

            if items.count > 1 { PageDots(count: items.count, current: page) }
        }
        .task(id: tmdb.credential) { await load() }
        // Automatické listování; ruční posun odpočet restartuje.
        .task(id: page) {
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled, items.count > 1 else { return }
            withAnimation { page = (page + 1) % items.count }
        }
    }

    private func load() async {
        guard let previews = try? await AddonClient.catalog(base: row.addon.base, type: row.catalog.type,
                                                            id: row.catalog.id) else { return }
        let top = Array(previews.prefix(7))
        items = top.map(Showcase.init(preview:))
        page = 0
        let client = tmdb.client
        await withDiscardingTaskGroup { group in
            for (index, preview) in top.enumerated() {
                group.addTask { @MainActor in
                    let loaded = await Showcase.load(preview, store: store, tmdb: client)
                    if index < items.count, items[index].preview == preview { items[index] = loaded }
                }
            }
        }
    }
}
