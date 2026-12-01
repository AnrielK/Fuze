import SwiftUI

/// Údaje pro velkou hlavičku: z TMDB, jinak z addonu, jinak jen z náhledu katalogu.
struct Showcase {
    let preview: MetaPreview
    var image: URL?
    /// Širokoúhlý obrázek pro karty na šířku.
    var backdrop: URL?
    var logo: URL?
    var title: String
    var overview: String?
    var rating: Double?
    var facts: [String]

    init(preview: MetaPreview) {
        self.preview = preview
        image = (preview.background ?? preview.poster).flatMap(URL.init(string:))
        backdrop = preview.background.flatMap(URL.init(string:))
        logo = preview.logo.flatMap(URL.init(string:))
        title = preview.name
        facts = [preview.year].compactMap { $0 }
    }

    mutating func apply(_ meta: MetaDetail) {
        image = meta.background.flatMap(URL.init(string:)) ?? image
        backdrop = meta.background.flatMap(URL.init(string:)) ?? backdrop
        logo = meta.logo.flatMap(URL.init(string:)) ?? logo
        title = meta.name
        overview = meta.description ?? overview
        rating = meta.imdbRating.flatMap(Double.init) ?? rating
        let year = meta.releaseInfo.map { String($0.prefix(4)) } ?? preview.year
        facts = [year, meta.genres?.first, meta.runtime].compactMap { $0 }.filter { !$0.isEmpty }
    }

    mutating func apply(_ info: TMDBInfo) {
        image = info.heroImage ?? image
        backdrop = info.backdrop ?? backdrop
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

