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
    /// Údaje se teprve načítají: místo textu se ukážou zástupné obdélníčky a hlavní banner
    /// ještě nezobrazí obrázek, aby se po načtení nevyměnil za jiný.
    var pending = false

    /// Zástupce, dokud ArtCache nevrátí opravdové údaje.
    static func placeholder(_ preview: MetaPreview) -> Showcase {
        var result = Showcase(preview: preview)
        result.pending = true
        return result
    }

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
        let meta = await store.meta(type: preview.type, id: preview.id)
        var info: TMDBInfo?
        // SCC jako jediný zdroj: TMDB se nedotazuje.
        let skipTMDB = MetadataPreferences.primary(for: preview.type) == .addon && !MetadataPreferences.fallback(for: preview.type)
        if let tmdb, !skipTMDB {
            let lookup = TMDBClient.imdbID(in: preview.id) ?? meta?.imdbID ?? preview.id
            info = try? await tmdb.info(id: lookup, type: preview.type, name: meta?.name ?? preview.name, year: preview.year)
        }
        return compose(preview, meta: meta, info: info)
    }

    /// Složí údaje podle Nastavení → Metadata: hlavní zdroj přepisuje, druhý doplní, co hlavní nemá.
    /// S vypnutým doplňováním jen hlavní zdroj (když k titulu nic nemá, zůstanou údaje z katalogu).
    static func compose(_ preview: MetaPreview, meta: MetaDetail?, info: TMDBInfo?) -> Showcase {
        var result = Showcase(preview: preview)
        let primary = MetadataPreferences.primary(for: preview.type)
        let fallback = MetadataPreferences.fallback(for: preview.type)
        switch primary {
        case .tmdb:
            if let meta, fallback { result.apply(meta) }
            if let info { result.apply(info) }
        case .addon:
            if let info, fallback { result.apply(info) }
            if let meta { result.apply(meta) }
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
        .font(.fuzePosterTitle)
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
                        CachedImage(url: art.pending ? nil : art.image) { $0.resizable().scaledToFill() } placeholder: {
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
                if art.pending {
                    SkeletonLine(width: compact ? 200 : 240, height: compact ? 34 : 40)
                    SkeletonLine(width: 190, height: 12)
                    if showOverview {
                        VStack(spacing: 6) {
                            SkeletonLine(width: 320, height: 11)
                            SkeletonLine(width: 250, height: 11)
                        }
                    }
                } else if let logo = art.logo {
                    LogoImage(url: logo, compact: compact) { title }
                        .frame(maxWidth: compact ? 320 : 340, maxHeight: compact ? 120 : 140)
                        .accessibilityLabel(art.title)
                } else {
                    title
                }
                if !art.pending { FactsLine(rating: art.rating, votes: art.votes, facts: art.facts) }
                if showOverview, !art.pending, let overview = art.overview {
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
            .font(compact ? .largeTitle.weight(.heavy) : .system(.largeTitle, weight: .black))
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

/// Logo titulu: během načítání obdélníček (ne textový název, ať se neprostřídají tři podoby),
/// název jen když se logo nepodaří načíst.
private struct LogoImage<Fallback: View>: View {
    let url: URL
    let compact: Bool
    @ViewBuilder let fallback: () -> Fallback
    @State private var image: UIImage?
    @State private var failed = false

    var body: some View {
        Group {
            if let image = image ?? ImageCache.shared.cached(url) {
                Image(uiImage: image).resizable().scaledToFit()
                    .transition(.opacity)
            } else if failed {
                fallback()
            } else {
                SkeletonLine(width: compact ? 200 : 240, height: compact ? 34 : 40)
            }
        }
        .task(id: url) {
            guard ImageCache.shared.cached(url) == nil else { return }
            let result = await ImageCache.shared.image(for: url)
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.2)) {
                image = result
                failed = result == nil
            }
        }
    }
}

/// Šedý zaoblený obdélníček na místě textu, který se ještě načítá.
struct SkeletonLine: View {
    /// nil = přes celou šířku.
    var width: CGFloat? = nil
    var height: CGFloat = 12

    var body: some View {
        RoundedRectangle(cornerRadius: min(height / 2, 6), style: .continuous)
            .fill(.white.opacity(0.12))
            .frame(width: width, height: height)
            .frame(maxWidth: width == nil ? .infinity : nil, alignment: .leading)
            .accessibilityHidden(true)
    }
}

/// Název karty: vlastní popisek, jinak název z údajů, a během načítání obdélníček.
struct ArtTitle: View {
    let label: String?
    let art: Showcase
    var font: Font = .footnote.weight(.medium)
    var lines = 1
    var skeletonWidth: CGFloat = 140
    var skeletonHeight: CGFloat = 11

    var body: some View {
        if let label {
            Text(label).font(font).lineLimit(lines)
        } else if art.pending {
            // Výška jako řádek textu, aby se karta po načtení neposunula.
            Text(" ").font(font).hidden()
                .overlay(alignment: .leading) { SkeletonLine(width: skeletonWidth, height: skeletonHeight) }
        } else {
            Text(art.title).font(font).lineLimit(lines)
        }
    }
}

/// Rok pod názvem karty; během načítání krátký obdélníček.
struct ArtYear: View {
    let year: String?
    let art: Showcase

    var body: some View {
        let value = year ?? (art.pending ? nil : art.facts.first.flatMap { $0.count == 4 && Int($0) != nil ? $0 : nil })
        if let value {
            Text(value).font(.fuzeMeta).foregroundStyle(.secondary)
        } else {
            // Výška jako řádek roku, aby karty v řadě lícovaly.
            Text(" ").font(.fuzeMeta).hidden()
                .overlay(alignment: .leading) {
                    if art.pending { SkeletonLine(width: 44, height: 9) }
                }
        }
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
