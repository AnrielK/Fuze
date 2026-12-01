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
    var votes: Int?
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
        votes = info.votes
        let year = info.year ?? facts.first
        let runtime = info.runtimeText ?? facts.last.flatMap { $0.contains("min") ? $0 : nil }
        facts = [year, info.genres.first, info.certification, runtime].compactMap { $0 }
    }

    @MainActor
    static func load(_ preview: MetaPreview, store: AddonStore, tmdb: TMDBClient?) async -> Showcase {
        var result = Showcase(preview: preview)
        // Údaje z addonu jsou základ; TMDB je přepíše tam, kde je má.
        let meta = await store.meta(type: preview.type, id: preview.id)
        if let meta { result.apply(meta) }
        if let tmdb {
            let lookup = TMDBClient.imdbID(in: preview.id) ?? meta?.imdbID ?? preview.id
            if let info = try? await tmdb.info(id: lookup, type: preview.type,
                                               name: meta?.name ?? preview.name, year: preview.year) {
                result.apply(info)
            }
        }
        return result
    }
}

struct FactsLine: View {
    let rating: Double?
    var votes: Int? = nil
    let facts: [String]

    var body: some View {
        HStack(spacing: 8) {
            if let rating {
                Text(rating.formatted(.number.precision(.fractionLength(1)))).foregroundStyle(.green)
            }
            if let votes {
                Text(votes.formatted(.number.notation(.compactName))).foregroundStyle(.secondary)
            }
            if !facts.isEmpty { Text(facts.joined(separator: " • ")) }
        }
        .font(.footnote.weight(.medium))
        .lineLimit(1)
    }
}

struct ArtHeader<Extra: View>: View {
    let art: Showcase
    let height: CGFloat
    var showOverview = true
    var compact = false
    /// Obrázek se při stažení dolů zvětší a při posunu nahoru jede pomaleji (paralaxa).
    var stretchy = false
    /// V karuselu se zvětšení dělá na celém karuselu (stránky ořezávají obsah), tady jen paralaxa.
    var compactMotion = false
    @ViewBuilder var extra: () -> Extra

    var body: some View {
        ZStack(alignment: .bottom) {
            ZStack {
                Color.clear
                    .overlay {
                        CachedImage(url: art.image) { $0.resizable().scaledToFill() } placeholder: {
                            Color.clear
                        }
                    }
                    .clipped()
                // Ztmavení pod textem, aby byl čitelný.
                LinearGradient(colors: [.clear, Color.fuzeBackground.opacity(0.75)],
                               startPoint: UnitPoint(x: 0.5, y: 0.4), endPoint: .bottom)
            }
            .frame(height: height)
            // Jen obrázek: text níže jede normálně se stránkou.
            .visualEffect { content, proxy in
                content.stretchy(proxy, height: height, scale: stretchy && !compactMotion, parallax: stretchy)
            }
            // Maska je až za posunem, takže přechod do pozadí zůstává vždy u spodního okraje
            // a nevznikne ostrá hrana. Sahá vysoko nad obrázek, aby při zvětšení nic neořízla.
            .mask(alignment: .bottom) {
                LinearGradient(stops: [.init(color: .black, location: 0),
                                       .init(color: .black, location: 0.8),
                                       .init(color: .black.opacity(0.55), location: 0.9),
                                       .init(color: .clear, location: 1)],
                               startPoint: .top, endPoint: .bottom)
                    .frame(height: height * 3)
            }
            VStack(spacing: 10) {
                if let logo = art.logo {
                    CachedImage(url: logo) { $0.resizable().scaledToFit() } placeholder: { title }
                        .frame(maxWidth: compact ? 320 : 340, maxHeight: compact ? 120 : 140)
                        .accessibilityLabel(art.title)
                } else {
                    title
                }
                FactsLine(rating: art.rating, votes: art.votes, facts: art.facts)
                if showOverview, let overview = art.overview {
                    Text(overview)
                        .font(.footnote)
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .foregroundStyle(.white.opacity(0.85))
                }
                extra()
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 12)
        }
        .frame(height: height)
        .contentShape(.rect)
    }

    private var title: some View { titleText }

    private var titleText: some View {
        Text(art.title)
            .font(.system(size: compact ? 36 : 42, weight: .heavy))
            .multilineTextAlignment(.center)
            .lineLimit(2)
            .minimumScaleFactor(0.5)
    }
}

extension ArtHeader where Extra == EmptyView {
    /// Hlavní banner: obrázek s paralaxou, text se posouvá se stránkou.
    init(carousel art: Showcase, height: CGFloat) {
        self.init(art: art, height: height, showOverview: true, compact: false, stretchy: true,
                  compactMotion: true) { EmptyView() }
    }

    init(art: Showcase, height: CGFloat, showOverview: Bool = true) {
        self.init(art: art, height: height, showOverview: showOverview, compact: false, stretchy: false,
                  compactMotion: false) { EmptyView() }
    }
}

struct PageDots: View {
    let count: Int
    /// Plynulá poloha (0 = první stránka); čárka se při listování přelévá mezi tečkami.
    var progress: CGFloat

    init(count: Int, current: Int) {
        self.count = count
        self.progress = CGFloat(current)
    }

    init(count: Int, progress: CGFloat) {
        self.count = count
        self.progress = progress
    }

    var body: some View {
        HStack(spacing: 6) {
            ForEach(0..<count, id: \.self) { index in
                let nearness = max(0, 1 - abs(progress - CGFloat(index)))
                Capsule()
                    .fill(Color.white.opacity(0.35 + 0.65 * nearness))
                    .frame(width: 7 + 15 * nearness, height: 7)
            }
        }
        .accessibilityHidden(true)
    }
}


extension VisualEffect {
    /// Zvětšení při přetažení nahoře a paralaxa při posunu, podle polohy ve ScrollView.
    func stretchy(_ proxy: GeometryProxy, height: CGFloat, scale: Bool, parallax: Bool) -> some VisualEffect {
        let y = proxy.frame(in: .scrollView(axis: .vertical)).minY
        // Stažení dolů: zvětšení od spodního okraje, aby nahoře nevzniklo prázdné místo.
        // Posun nahoru: obrázek se postupně přibližuje.
        let pull = scale && y > 0 ? 1 + y / height : 1
        let zoom = parallax && y < 0 ? 1 + min(-y, height) / height * 0.5 : 1
        return self
            .scaleEffect(pull, anchor: .bottom)
            .scaleEffect(zoom, anchor: .center)
    }
}
