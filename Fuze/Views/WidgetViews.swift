import SwiftUI
import CryptoKit

struct WidgetState {
    let items: [WidgetItem]
    let loading: Bool
    let error: String?
    let row: HomeRow?
}

/// Načte položky zdroje a předá je obsahu.
struct WidgetData<Content: View>: View {
    @Environment(AddonStore.self) private var store
    @Environment(WatchStore.self) private var watch
    @Environment(WatchlistStore.self) private var watchlist
    @Environment(TraktService.self) private var trakt
    @AppStorage(ContinueSource.key) private var continueSource = ContinueSource.local.rawValue

    let source: WidgetSource
    /// Jen filmy / jen seriály (Můj seznam, Pokračovat ve sledování); nil = vše.
    var mediaType: String? = nil
    @ViewBuilder let content: (WidgetState) -> Content

    @SwiftUI.State private var loaded: [MetaPreview]?
    @SwiftUI.State private var error: String?

    private var row: HomeRow? { HomeRow.find(source, in: store.addons) }

    private var items: [WidgetItem] {
        guard let mediaType else { return allItems }
        return allItems.filter { $0.preview.type == mediaType }
    }

    private var allItems: [WidgetItem] {
        switch source {
        case .continueWatching:
            WatchStore.unique(continueSource == ContinueSource.trakt.rawValue && trakt.isConnected ? watch.remoteEntries : watch.entries).map {
                WidgetItem(preview: $0.context.item, context: $0.context,
                           progress: min($0.position / max($0.duration, 1), 1), label: $0.context.title)
            }
        case .watchlist:
            watchlist.items.map { WidgetItem(preview: $0) }
        case .catalog, .thematic:
            (loaded ?? []).map { WidgetItem(preview: $0) }
        }
    }

    private var thematicKey: String? {
        if case let .thematic(key) = source { return key }
        return nil
    }

    var body: some View {
        let row = row
        let thematicBase = thematicKey.flatMap { _ in ThematicCatalog.addon(in: store.addons)?.base }
        let loads = row != nil || thematicBase != nil
        content(WidgetState(items: items, loading: loads && loaded == nil && error == nil,
                            error: thematicKey != nil && thematicBase == nil ? "Chybí doplněk Stream Cinema." : error,
                            row: row))
            .task(id: row?.id ?? thematicKey.map { "\($0)|\(thematicBase ?? "")" }) {
                do {
                    if let row {
                        loaded = try await CatalogCache.items(row)
                    } else if let key = thematicKey, let base = thematicBase {
                        loaded = try await ThematicCatalog.items(key, base: base)
                    } else {
                        return
                    }
                    error = nil
                } catch {
                    if Task.isCancelled { return }
                    self.error = error.localizedDescription
                }
            }
    }
}

/// Načte k titulu obrázky a údaje (TMDB nebo addon).
struct ArtLoader<Content: View>: View {
    @Environment(AddonStore.self) private var store
    @Environment(TMDBSettings.self) private var tmdb
    let preview: MetaPreview
    @ViewBuilder let content: (Showcase) -> Content
    @State private var art: Showcase?

    var body: some View {
        // Už načtené údaje se použijí hned, ať karta po návratu nebliká přes zástupce.
        content(art ?? ArtCache.cached(preview, tmdb: !tmdb.credential.isEmpty) ?? .placeholder(preview))
            .task(id: "\(preview.type)|\(preview.id)|\(tmdb.credential.isEmpty)") {
                art = await ArtCache.art(preview, store: store, tmdb: tmdb.client)
            }
    }
}

struct ItemLink<Label: View>: View {
    @Environment(Ambient.self) private var ambient
    let item: WidgetItem
    @ViewBuilder let label: () -> Label
    @State private var streams: PlaybackContext?

    var body: some View {
        if let context = item.context, context.item.type != WebDAVFile.type {
            // Zdroje jako skleněné okno ve stylu vyhledávání (stejně jako z detailu).
            Button(action: { streams = context }, label: label)
                .buttonStyle(.plain)
                .sheet(item: $streams) { context in
                    NavigationStack { StreamsView(context: context, modal: true) }
                        .presentationDetents([.large])
                        .presentationBackground { GlassSheetBackground(url: ambient.url) }
                }
        } else if let context = item.context {
            NavigationLink(value: context, label: label).buttonStyle(.plain)
        } else {
            NavigationLink(value: item.preview, label: label).buttonStyle(.plain)
        }
    }
}

struct RemoteImage: View {
    let url: URL?
    var symbol = "film"

    var body: some View {
        CachedImage(url: url) { $0.resizable().scaledToFill() } placeholder: {
            Rectangle().fill(.white.opacity(0.07))
                .overlay(Image(systemName: symbol).foregroundStyle(.tertiary))
        }
    }
}

/// Obrázek v pevném poměru stran, oříznutý do zaobleného obdélníku.
struct FramedImage: View {
    let url: URL?
    var ratio: CGFloat = 2 / 3
    var corner: CGFloat = 16

    var body: some View {
        Color.clear
            .aspectRatio(ratio, contentMode: .fit)
            .overlay { RemoteImage(url: url) }
            .overlay { PosterDepthOverlay(corner: PosterStyle.shared.scaled(corner)) }
            .clipShape(.rect(cornerRadius: PosterStyle.shared.scaled(corner), style: .continuous))
    }
}

private extension MetaPreview {
    var posterURL: URL? { poster.flatMap(URL.init(string:)) }
}

// MARK: - Widget na domovské obrazovce

struct WidgetView: View {
    @Environment(AddonStore.self) private var store
    @Environment(WidgetStore.self) private var widgets
    let widget: HomeWidget

    var body: some View {
        WidgetData(source: widget.source, mediaType: widget.mediaType, content: content)
    }

    @ViewBuilder
    private func content(_ state: WidgetState) -> some View {
            if widget.style == .hero {
                if !state.items.isEmpty {
                    HeroCarousel(items: Array(state.items.prefix(7)))
                } else if state.loading {
                    Rectangle().fill(.white.opacity(0.04)).frame(height: 580)
                }
            } else if widget.source == .continueWatching {
                ContinueSection(title: widgets.title(widget, addons: store.addons), style: widget.style, items: state.items)
            } else if !state.items.isEmpty || state.loading || state.error != nil {
                VStack(alignment: .leading, spacing: 12) {
                    if case let .thematic(key) = widget.source {
                        ThematicHeader(widget: widget, key: key)
                    } else {
                        SectionHeader(title: widgets.title(widget, addons: store.addons),
                                      route: state.row.map { CatalogRoute(row: $0, search: nil) })
                    }
                    if let error = state.error {
                        Text(error).font(.caption).foregroundStyle(.secondary).padding(.horizontal)
                    } else if state.items.isEmpty {
                        ProgressView().frame(maxWidth: .infinity, minHeight: 220)
                    } else {
                        WidgetBody(style: widget.style, items: state.items)
                    }
                }
            }
    }
}

/// Nadpis widgetu tematického seznamu: přepínání seznamů v nabídce a šipka na celý seznam.
private struct ThematicHeader: View {
    @Environment(AddonStore.self) private var store
    @Environment(WidgetStore.self) private var widgets
    let widget: HomeWidget
    let key: String

    var body: some View {
        HStack {
            Menu {
                Picker("Tematický seznam", selection: Binding(get: { key }, set: { switchTo($0) })) {
                    ForEach(ThematicCatalog.all, id: \.key) { list in
                        Label(list.label, systemImage: list.symbol).tag(list.key)
                    }
                }
            } label: {
                PillLabel(title: widget.title.flatMap { $0.isEmpty ? nil : $0 } ?? ThematicCatalog.label(key))
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            Spacer()
            if let route = CatalogRoute.thematic(key, addons: store.addons) {
                NavigationLink(value: route) { CircleIcon(symbol: "arrow.right") }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Zobrazit celý seznam")
            }
        }
        .padding(.horizontal)
    }

    /// Přepnutí se uloží do widgetu (zůstane i po restartu).
    private func switchTo(_ newKey: String) {
        widgets.edit(store.addons) { list in
            guard let index = list.firstIndex(where: { $0.id == widget.id }) else { return }
            list[index].source = .thematic(key: newKey)
        }
    }
}

/// Pokračovat ve sledování: nadpis s nabídkou a prázdný stav místo skrytí.
/// Odkud se berou rozkoukané tituly na domovské obrazovce.
enum ContinueSource: String {
    case local, trakt
    static let key = "continueSource"
}

private struct ContinueSection: View {
    @Environment(WatchStore.self) private var watch
    @Environment(AddonStore.self) private var store
    @Environment(TraktService.self) private var trakt
    @AppStorage(ContinueSource.key) private var source = ContinueSource.local.rawValue
    let title: String
    let style: WidgetStyle
    let items: [WidgetItem]
    @State private var confirmClear = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Menu {
                let fromTrakt = source == ContinueSource.trakt.rawValue && trakt.isConnected
                Button("Vše lokálně", systemImage: fromTrakt ? "iphone" : "checkmark") {
                    source = ContinueSource.local.rawValue
                }
                Button(trakt.isConnected ? "Vše z Traktu" : "Vše z Traktu (připoj v Nastavení)",
                       systemImage: fromTrakt ? "checkmark" : "play.rectangle") {
                    source = ContinueSource.trakt.rawValue
                    Task { await trakt.sync(watch: watch, store: store, force: true) }
                }
                .disabled(!trakt.isConnected)
                if fromTrakt {
                    Button("Synchronizovat s Traktem", systemImage: "arrow.triangle.2.circlepath") {
                        Task { await trakt.sync(watch: watch, store: store, force: true) }
                    }
                }
                Divider()
                Button("Vymazat místní historii", systemImage: "trash", role: .destructive) { confirmClear = true }
                    .disabled(watch.entries.isEmpty)
            } label: {
                PillLabel(title: title)
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .padding(.horizontal)
            .confirmationDialog("Vymazat rozkoukané?", isPresented: $confirmClear, titleVisibility: .visible) {
                Button("Vymazat", role: .destructive) { watch.removeAll() }
            } message: {
                Text("Smaže se jen seznam rozkoukaných v tomto zařízení.")
            }

            if items.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    RoundedRectangle(cornerRadius: PosterStyle.shared.scaled(16))
                        .fill(.white.opacity(0.08))
                        .frame(width: 260, height: 146)
                        .overlay {
                            VStack(spacing: 4) {
                                Text("Zatím nic").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                                Text("Rozkoukané filmy a díly se objeví tady")
                                    .font(.caption).foregroundStyle(.tertiary).multilineTextAlignment(.center)
                            }
                            .padding()
                        }
                    Capsule().fill(.white.opacity(0.08)).frame(width: 140, height: 10)
                    Capsule().fill(.white.opacity(0.06)).frame(width: 80, height: 10)
                }
                .padding(.horizontal)
            } else {
                WidgetBody(style: style == .hero ? .wide : style, items: items)
            }
        }
    }
}

struct WidgetBody: View {
    let style: WidgetStyle
    let items: [WidgetItem]

    var body: some View {
        switch style {
        case .hero: HeroCarousel(items: Array(items.prefix(7)))
        case .spotlight: SpotlightCard(items: items)
        case .cinematic: CinematicRow(items: items)
        case .wide: WideRow(items: items)
        case .classic: ClassicRow(items: items)
        case .numbered: NumberedRow(items: items)
        case .cards: CardStackRow(items: items)
        }
    }
}

private struct Rail<Content: View>: View {
    var spacing: CGFloat = 14
    @ViewBuilder let content: () -> Content

    var body: some View {
        ScrollView(.horizontal) {
            LazyHStack(alignment: .top, spacing: spacing, content: content)
        }
        .scrollIndicators(.hidden)
        .contentMargins(.horizontal, 16, for: .scrollContent)
    }
}

private struct ProgressOverlay: View {
    let progress: Double?

    var body: some View {
        if let progress {
            ProgressView(value: progress).tint(.white).padding(8)
        }
    }
}

struct ClassicRow: View {
    let items: [WidgetItem]

    var body: some View {
        Rail {
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                ItemLink(item: item) { PosterCard(item: item.preview, progress: item.progress) }
            }
        }
    }
}

struct NumberedRow: View {
    let items: [WidgetItem]

    var body: some View {
        Rail {
            ForEach(Array(items.prefix(10).enumerated()), id: \.offset) { index, item in
                ItemLink(item: item) {
                    PosterCard(item: item.preview, width: PosterStyle.shared.cardWidth * 1.08, progress: item.progress)
                        .overlay(alignment: .topLeading) {
                            Text("\(index + 1)")
                                .font(.system(size: 46, weight: .black, design: .rounded))
                                .foregroundStyle(.white)
                                .shadow(color: .black.opacity(0.7), radius: 8)
                                .padding(.leading, 10)
                                .accessibilityHidden(true)
                        }
                }
            }
        }
    }
}

struct WideRow: View {
    let items: [WidgetItem]

    var body: some View {
        Rail {
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                ItemLink(item: item) { WideCard(item: item).frame(width: 260) }
            }
        }
    }
}

struct WideCard: View {
    let item: WidgetItem

    var body: some View {
        ArtLoader(preview: item.preview) { art in
            VStack(alignment: .leading, spacing: 6) {
                FramedImage(url: art.backdrop ?? art.image, ratio: 16 / 9, corner: 14)
                    .overlay(alignment: .bottom) { ProgressOverlay(progress: item.progress) }
                if !PosterStyle.shared.hideLabels {
                    ArtTitle(label: item.label, art: art, skeletonWidth: 160)
                    ArtYear(year: item.preview.year, art: art)
                }
            }
        }
    }
}

struct CinematicRow: View {
    let items: [WidgetItem]

    var body: some View {
        ScrollView(.horizontal) {
            LazyHStack(spacing: 12) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    ItemLink(item: item) {
                        ArtLoader(preview: item.preview) { art in
                            Color.clear
                                .aspectRatio(16 / 10, contentMode: .fit)
                                .overlay { RemoteImage(url: art.backdrop ?? art.image) }
                                .overlay {
                                    LinearGradient(colors: [.clear, .black.opacity(0.75)],
                                                   startPoint: .center, endPoint: .bottom)
                                }
                                .overlay(alignment: .bottom) {
                                    VStack(spacing: 4) {
                                        if item.label == nil && art.pending {
                                            // Zástupné obdélníčky na středu, dokud se nenačte název a rok.
                                            SkeletonLine(width: 170, height: 20)
                                            SkeletonLine(width: 60, height: 12)
                                        } else {
                                            Text(item.label ?? art.title).font(.title3.bold()).lineLimit(1)
                                            if let year = item.preview.year ?? art.facts.first {
                                                Text(year).font(.subheadline).foregroundStyle(.white.opacity(0.8))
                                            }
                                        }
                                    }
                                    .padding(16)
                                }
                                .overlay(alignment: .bottom) { ProgressOverlay(progress: item.progress) }
                                .clipShape(.rect(cornerRadius: PosterStyle.shared.scaled(22)))
                        }
                    }
                    .containerRelativeFrame(.horizontal) { width, _ in width - 48 }
                    .scrollTransition { content, phase in
                        content.scaleEffect(phase.isIdentity ? 1 : 0.92).opacity(phase.isIdentity ? 1 : 0.7)
                    }
                }
            }
            .scrollTargetLayout()
        }
        .scrollTargetBehavior(.viewAligned)
        .scrollIndicators(.hidden)
        .contentMargins(.horizontal, 24, for: .scrollContent)
    }
}

struct CardStackRow: View {
    let items: [WidgetItem]

    var body: some View {
        ScrollView(.horizontal) {
            LazyHStack(spacing: -50) {
                ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                    ItemLink(item: item) {
                        FramedImage(url: item.preview.posterURL, corner: 20)
                            .frame(width: 190)
                            .shadow(color: .black.opacity(0.6), radius: 12, x: 4)
                    }
                    .zIndex(Double(-index))
                    .scrollTransition { content, phase in
                        content
                            .scaleEffect(phase.isIdentity ? 1 : 0.84)
                            .rotationEffect(.degrees(phase.value * 8))
                            .offset(y: abs(phase.value) * 14)
                    }
                }
            }
            .scrollTargetLayout()
            .padding(.vertical, 16)
        }
        .scrollTargetBehavior(.viewAligned)
        .scrollIndicators(.hidden)
        .contentMargins(.horizontal, 28, for: .scrollContent)
    }
}

struct SpotlightCard: View {
    let items: [WidgetItem]

    var body: some View {
        if let first = items.first {
            VStack(alignment: .leading, spacing: 0) {
                ItemLink(item: first) {
                    ArtLoader(preview: first.preview) { art in
                        Color.clear
                            .aspectRatio(4 / 3, contentMode: .fit)
                            .overlay { RemoteImage(url: art.backdrop ?? art.image) }
                            .overlay {
                                LinearGradient(colors: [.black.opacity(0.6), .clear, .clear],
                                               startPoint: .top, endPoint: .bottom)
                            }
                            // Spodek banneru plynule přechází do rozmazaného pozadí (jako karta dílu).
                            .mask {
                                LinearGradient(stops: [.init(color: .black, location: 0),
                                                       .init(color: .black, location: 0.7),
                                                       .init(color: .clear, location: 1)],
                                               startPoint: .top, endPoint: .bottom)
                            }
                            .overlay(alignment: .topLeading) {
                                VStack(alignment: .leading, spacing: 2) {
                                    ArtTitle(label: first.label, art: art, font: .title2.bold(), lines: 2,
                                             skeletonWidth: 180, skeletonHeight: 22)
                                    if let year = first.preview.year ?? art.facts.first {
                                        Text(year).font(.subheadline).foregroundStyle(.white.opacity(0.8))
                                    }
                                }
                                .padding(20)
                            }
                            .clipped()
                    }
                }
                ScrollView(.horizontal) {
                    LazyHStack(alignment: .top, spacing: 12) {
                        ForEach(Array(items.dropFirst().prefix(12).enumerated()), id: \.offset) { _, item in
                            ItemLink(item: item) {
                                ArtLoader(preview: item.preview) { art in
                                    VStack(alignment: .leading, spacing: 4) {
                                        FramedImage(url: art.backdrop ?? art.image, ratio: 16 / 9, corner: 10)
                                        ArtTitle(label: item.label, art: art, font: .subheadline.weight(.medium),
                                                 skeletonWidth: 110)
                                        Text(item.preview.year ?? " ").font(.caption).foregroundStyle(.secondary)
                                    }
                                    .frame(width: 150)
                                }
                            }
                        }
                    }
                }
                .scrollIndicators(.hidden)
                .contentMargins(16, for: .scrollContent)
            }
            .background {
                // Stejný obrázek přes celou kartu, rozmazaný: pod banner plynule navazuje matné sklo.
                ArtLoader(preview: first.preview) { art in
                    GeometryReader { proxy in
                        RemoteImage(url: art.backdrop ?? art.image)
                            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .top)
                            .blur(radius: 28)
                            .overlay(Color.black.opacity(0.3))
                            .overlay {
                                LinearGradient(colors: [.clear, .black.opacity(0.35)], startPoint: .center, endPoint: .bottom)
                            }
                    }
                }
            }
            .overlay { PosterDepthOverlay(corner: PosterStyle.shared.scaled(24)) }
            .clipShape(.rect(cornerRadius: PosterStyle.shared.scaled(24), style: .continuous))
            .padding(.horizontal)
        }
    }
}

struct HeroCarousel: View {
    @Environment(AddonStore.self) private var store
    @Environment(TMDBSettings.self) private var tmdb
    @Environment(Ambient.self) private var ambient
    let items: [WidgetItem]
    @State private var page: Int? = 0
    /// Plynulá poloha listování (např. 1,4), podle ní se animují tečky.
    @State private var progress: CGFloat = 0
    private let height: CGFloat = 580

    var body: some View {
        VStack(spacing: 14) {
            ScrollView(.horizontal) {
                LazyHStack(spacing: 0) {
                    ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                        ItemLink(item: item) {
                            ArtLoader(preview: item.preview) { ArtHeader(carousel: $0, height: height) }
                        }
                        .containerRelativeFrame(.horizontal)
                        // Obsah stránky stojí na místě a stránka se přes něj jen posouvá,
                        // takže se nový obrázek odkrývá přes starý.
                        .visualEffect { content, proxy in
                            content.offset(x: -proxy.frame(in: .scrollView(axis: .horizontal)).minX)
                        }
                        .clipped()
                        .zIndex(Double(index))
                        .id(index)
                    }
                }
                .scrollTargetLayout()
            }
            .scrollTargetBehavior(.paging)
            .scrollPosition(id: $page)
            .onScrollGeometryChange(for: CGFloat.self) { geometry in
                geometry.contentOffset.x / max(geometry.containerSize.width, 1)
            } action: { _, value in
                progress = value
            }
            .scrollIndicators(.hidden)
            .scrollClipDisabled()
            .frame(height: height)
            // Při stažení dolů se zvětší celý banner, aby nahoře nevzniklo prázdné místo.
            .visualEffect { content, proxy in
                content.stretchy(proxy, height: height, scale: true, parallax: false)
            }
            .zIndex(-1)

            if items.count > 1 { PageDots(count: items.count, progress: progress) }
        }
        // Pozadí obrazovky přebírá barvy aktuální stránky.
        .task(id: page) {
            guard let page, page < items.count else { return }
            let art = await ArtCache.art(items[page].preview, store: store, tmdb: tmdb.client)
            // Barvy z obrázku, který je opravdu vidět.
            if !Task.isCancelled { ambient.url = art.image ?? art.backdrop }
        }
    }
}

// MARK: - Náhledy stylů pro editor

struct StylePreview: View {
    let style: WidgetStyle
    let items: [MetaPreview]

    private func url(_ index: Int, wide: Bool = false) -> URL? {
        guard index < items.count else { return nil }
        let item = items[index]
        return ((wide ? item.background : nil) ?? item.poster).flatMap(URL.init(string:))
    }

    private func name(_ index: Int) -> String { index < items.count ? items[index].name : " " }
    private func year(_ index: Int) -> String { index < items.count ? items[index].year ?? " " : " " }

    var body: some View {
        Group {
            switch style {
            case .hero:
                Color.clear.aspectRatio(3 / 4, contentMode: .fit)
                    .overlay { RemoteImage(url: url(0)) }
                    .overlay { LinearGradient(colors: [.clear, .black.opacity(0.85)], startPoint: .center, endPoint: .bottom) }
                    .overlay(alignment: .bottom) {
                        VStack(spacing: 8) {
                            Text(name(0)).font(.title.weight(.heavy)).multilineTextAlignment(.center).lineLimit(2)
                            PageDots(count: 5, current: 0)
                        }
                        .padding(16)
                    }
                    .clipShape(.rect(cornerRadius: 20))
            case .spotlight:
                VStack(alignment: .leading, spacing: 0) {
                    Color.clear.aspectRatio(16 / 10, contentMode: .fit)
                        .overlay { RemoteImage(url: url(0, wide: true)) }
                        .overlay { LinearGradient(colors: [.black.opacity(0.6), .clear], startPoint: .top, endPoint: .center) }
                        .overlay(alignment: .topLeading) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(name(0)).font(.title2.bold()).lineLimit(1)
                                Text(year(0)).font(.subheadline).foregroundStyle(.white.opacity(0.8))
                            }
                            .padding(16)
                        }
                        .clipped()
                    HStack(alignment: .top, spacing: 10) {
                        ForEach(1..<4, id: \.self) { index in
                            VStack(alignment: .leading, spacing: 2) {
                                FramedImage(url: url(index, wide: true), ratio: 16 / 9, corner: 8)
                                Text(name(index)).font(.caption.weight(.medium)).lineLimit(1)
                                Text(year(index)).font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(12)
                }
                .background {
                    RemoteImage(url: url(0, wide: true)).blur(radius: 30).overlay(Color.black.opacity(0.45))
                }
                .clipShape(.rect(cornerRadius: 20))
            case .cinematic:
                Color.clear.aspectRatio(16 / 10, contentMode: .fit)
                    .overlay { RemoteImage(url: url(0, wide: true)) }
                    .overlay { LinearGradient(colors: [.clear, .black.opacity(0.75)], startPoint: .center, endPoint: .bottom) }
                    .overlay(alignment: .bottom) {
                        VStack(spacing: 2) {
                            Text(name(0)).font(.title.bold()).lineLimit(1)
                            Text(year(0)).font(.subheadline).foregroundStyle(.white.opacity(0.8))
                        }
                        .padding(14)
                    }
                    .clipShape(.rect(cornerRadius: 20))
            case .wide:
                VStack(spacing: 10) {
                    ForEach(0..<2, id: \.self) { index in
                        HStack(spacing: 12) {
                            FramedImage(url: url(index, wide: true), ratio: 16 / 9, corner: 12)
                                .frame(width: 170)
                                .overlay(alignment: .bottom) {
                                    ProgressView(value: 0.35 + Double(index) * 0.3).tint(.white).padding(8)
                                }
                            VStack(alignment: .leading, spacing: 2) {
                                Text(name(index)).font(.subheadline.weight(.semibold)).lineLimit(2)
                                Text(year(index)).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 0)
                        }
                    }
                }
            case .classic, .numbered:
                HStack(alignment: .top, spacing: 10) {
                    ForEach(0..<3, id: \.self) { index in
                        VStack(spacing: 6) {
                            FramedImage(url: url(index), corner: 14)
                                .overlay(alignment: .topLeading) {
                                    if style == .numbered {
                                        Text("\(index + 1)")
                                            .font(.system(size: 44, weight: .black, design: .rounded))
                                            .shadow(color: .black.opacity(0.7), radius: 6)
                                            .padding(.leading, 8)
                                    }
                                }
                            Text(name(index)).font(.caption).lineLimit(1)
                        }
                    }
                }
            case .cards:
                ZStack {
                    ForEach([3, 4, 1, 2, 0], id: \.self) { index in
                        let offset = CGFloat([0, -1, 1, -2, 2][index])
                        FramedImage(url: url(index), corner: 18)
                            .frame(width: index == 0 ? 170 : 150)
                            .scaleEffect(1 - abs(offset) * 0.06)
                            .rotationEffect(.degrees(Double(offset) * 3))
                            .offset(x: offset * 40)
                            .shadow(color: .black.opacity(0.6), radius: 10)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 280)
            }
        }
        .allowsHitTesting(false)
    }
}

// MARK: - Mezipaměť obrázků

/// Kvalita stahovaných obrázků z TMDB.
enum ImageQuality: String, CaseIterable, Identifiable {
    case high, balanced, dataSaver
    var id: String { rawValue }
    var name: String {
        switch self {
        case .high: "Vysoká"
        case .balanced: "Vyvážená"
        case .dataSaver: "Úspora dat"
        }
    }
}

/// Obrázky v paměti a na disku (Caches/Images) s limitem velikosti a stáří.
final class ImageCache: @unchecked Sendable {
    static let shared = ImageCache()

    static let qualityKey = "imageQuality"
    static let sizeKey = "imageCacheMB"
    static let daysKey = "imageCacheDays"

    private let memory = NSCache<NSURL, UIImage>()
    private let directory: URL
    private let session: URLSession
    private let lock = NSLock()
    private var writes = 0

    private init() {
        memory.totalCostLimit = 120 * 1024 * 1024
        directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Images", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let config = URLSessionConfiguration.default
        config.urlCache = nil
        config.httpMaximumConnectionsPerHost = 6
        session = URLSession(configuration: config)
    }

    static var quality: ImageQuality {
        ImageQuality(rawValue: UserDefaults.standard.string(forKey: qualityKey) ?? "") ?? .balanced
    }
    static var limitMB: Int {
        let value = UserDefaults.standard.integer(forKey: sizeKey)
        return value > 0 ? value : 200
    }
    static var days: Int {
        let value = UserDefaults.standard.integer(forKey: daysKey)
        return value > 0 ? value : 3
    }

    /// U TMDB obrázků zvolí velikost podle nastavené kvality.
    static func adjusted(_ url: URL) -> URL {
        guard url.host?.contains("image.tmdb.org") == true else { return url }
        var parts = url.path.split(separator: "/").map(String.init)
        guard parts.count >= 4, parts[0] == "t", parts[1] == "p" else { return url }
        let size = parts[2]
        switch quality {
        case .high: return url
        case .balanced: if size == "original" { parts[2] = "w1280" }
        case .dataSaver:
            if ["original", "w1280"].contains(size) { parts[2] = "w780" }
            else if ["w780", "w500"].contains(size) { parts[2] = "w342" }
            else if size.hasPrefix("h") { parts[2] = "w185" }
        }
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.path = "/" + parts.joined(separator: "/")
        return components?.url ?? url
    }

    func cached(_ url: URL?) -> UIImage? {
        guard let url else { return nil }
        return memory.object(forKey: Self.adjusted(url) as NSURL)
    }

    func image(for original: URL) async -> UIImage? {
        let url = Self.adjusted(original)
        if let hit = memory.object(forKey: url as NSURL) { return hit }
        let file = directory.appendingPathComponent(Self.key(url))
        let maxAge = TimeInterval(Self.days) * 86_400
        if let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
           let created = attributes[.creationDate] as? Date, Date.now.timeIntervalSince(created) < maxAge,
           let data = try? Data(contentsOf: file), let image = await Self.decode(data) {
            // Datum změny slouží jako poslední použití pro mazání nejstarších.
            try? FileManager.default.setAttributes([.modificationDate: Date.now], ofItemAtPath: file.path)
            store(image, data.count, url)
            return image
        }
        guard let (data, response) = try? await session.data(from: url),
              (response as? HTTPURLResponse)?.statusCode ?? 200 < 400,
              let image = await Self.decode(data) else { return nil }
        store(image, data.count, url)
        try? FileManager.default.removeItem(at: file)
        try? data.write(to: file, options: .atomic)
        lock.lock(); writes += 1; let trim = writes % 25 == 0; lock.unlock()
        if trim { Task.detached(priority: .background) { self.trim() } }
        return image
    }

    private func store(_ image: UIImage, _ bytes: Int, _ url: URL) {
        memory.setObject(image, forKey: url as NSURL, cost: max(bytes, Int(image.size.width * image.size.height * image.scale * image.scale * 4)))
    }

    private static func decode(_ data: Data) async -> UIImage? {
        guard let image = UIImage(data: data) else { return nil }
        return await image.byPreparingForDisplay() ?? image
    }

    private static func key(_ url: URL) -> String {
        SHA256.hash(data: Data(url.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func files() -> [(url: URL, size: Int, created: Date, used: Date)] {
        let keys: [URLResourceKey] = [.fileSizeKey, .creationDateKey, .contentModificationDateKey]
        let list = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys)) ?? []
        return list.compactMap { url in
            guard let values = try? url.resourceValues(forKeys: Set(keys)) else { return nil }
            return (url, values.fileSize ?? 0, values.creationDate ?? .distantPast, values.contentModificationDate ?? .distantPast)
        }
    }

    /// Smaže prošlé obrázky a pak nejdéle nepoužité, dokud se nevejde do limitu.
    func trim() {
        let maxAge = TimeInterval(Self.days) * 86_400
        var total = 0
        var kept: [(url: URL, size: Int, created: Date, used: Date)] = []
        for file in files() {
            if Date.now.timeIntervalSince(file.created) > maxAge {
                try? FileManager.default.removeItem(at: file.url)
            } else {
                kept.append(file)
                total += file.size
            }
        }
        let limit = Self.limitMB * 1024 * 1024
        for file in kept.sorted(by: { $0.used < $1.used }) where total > limit {
            try? FileManager.default.removeItem(at: file.url)
            total -= file.size
        }
    }

    func diskUsage() -> Int { files().reduce(0) { $0 + $1.size } }

    func clear() {
        memory.removeAllObjects()
        for file in files() { try? FileManager.default.removeItem(at: file.url) }
    }
}

/// Náhrada AsyncImage, která používá ImageCache, takže obrázky po návratu neblikají.
struct CachedImage<Content: View, Placeholder: View>: View {
    let url: URL?
    let content: (Image) -> Content
    let placeholder: () -> Placeholder
    @State private var loaded: UIImage?
    @State private var loadedURL: URL?

    init(url: URL?, @ViewBuilder content: @escaping (Image) -> Content,
         @ViewBuilder placeholder: @escaping () -> Placeholder) {
        self.url = url
        self.content = content
        self.placeholder = placeholder
    }

    var body: some View {
        let image = (loadedURL == url ? loaded : nil) ?? ImageCache.shared.cached(url)
        Group {
            if let image {
                content(Image(uiImage: image))
            } else {
                placeholder()
            }
        }
        .task(id: url) {
            guard let url, ImageCache.shared.cached(url) == nil else { return }
            let result = await ImageCache.shared.image(for: url)
            if !Task.isCancelled {
                withAnimation(.easeOut(duration: 0.2)) {
                    loaded = result
                    loadedURL = url
                }
            }
        }
    }
}
