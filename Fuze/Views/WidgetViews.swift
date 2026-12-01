import SwiftUI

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

    let source: WidgetSource
    @ViewBuilder let content: (WidgetState) -> Content

    @SwiftUI.State private var loaded: [MetaPreview]?
    @SwiftUI.State private var error: String?

    private var row: HomeRow? { HomeRow.find(source, in: store.addons) }

    private var items: [WidgetItem] {
        switch source {
        case .continueWatching:
            watch.entries.map {
                WidgetItem(preview: $0.context.item, context: $0.context,
                           progress: min($0.position / max($0.duration, 1), 1), label: $0.context.title)
            }
        case .watchlist:
            watchlist.items.map { WidgetItem(preview: $0) }
        case .catalog:
            (loaded ?? []).map { WidgetItem(preview: $0) }
        }
    }

    var body: some View {
        let row = row
        content(WidgetState(items: items, loading: row != nil && loaded == nil && error == nil, error: error, row: row))
            .task(id: row?.id) {
                guard let row else { return }
                do {
                    loaded = try await CatalogCache.items(row)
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
        content(art ?? Showcase(preview: preview))
            .task(id: "\(preview.type)|\(preview.id)|\(tmdb.credential.isEmpty)") {
                art = await ArtCache.art(preview, store: store, tmdb: tmdb.client)
            }
    }
}

struct ItemLink<Label: View>: View {
    let item: WidgetItem
    @ViewBuilder let label: () -> Label

    var body: some View {
        if let context = item.context {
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
        AsyncImage(url: url) { $0.resizable().scaledToFill() } placeholder: {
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
            .clipShape(.rect(cornerRadius: corner))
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
        WidgetData(source: widget.source, content: content)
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
                    SectionHeader(title: widgets.title(widget, addons: store.addons),
                                  route: state.row.map { CatalogRoute(row: $0, search: nil) })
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

/// Pokračovat ve sledování: nadpis s nabídkou a prázdný stav místo skrytí.
private struct ContinueSection: View {
    @Environment(WatchStore.self) private var watch
    let title: String
    let style: WidgetStyle
    let items: [WidgetItem]
    @State private var confirmClear = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Menu {
                Button("Vše lokálně", systemImage: "checkmark") {}
                Button("Vše z Traktu", systemImage: "play.rectangle") {}
                    .disabled(true)
                Divider()
                Button("Vymazat místní historii", systemImage: "trash", role: .destructive) { confirmClear = true }
                    .disabled(watch.entries.isEmpty)
            } label: {
                HStack(spacing: 8) {
                    Text(title).font(.title3.bold()).lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down").font(.footnote.weight(.semibold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 16)
                .padding(.vertical, 9)
                .background(.white.opacity(0.1), in: .capsule)
                .contentShape(.capsule)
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
                    RoundedRectangle(cornerRadius: 16)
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
                    PosterCard(item: item.preview, width: 135, progress: item.progress)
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
                Text(item.label ?? art.title).font(.footnote.weight(.medium)).lineLimit(1)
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
                                    VStack(spacing: 2) {
                                        Text(item.label ?? art.title).font(.title3.bold()).lineLimit(1)
                                        if let year = item.preview.year ?? art.facts.first {
                                            Text(year).font(.subheadline).foregroundStyle(.white.opacity(0.8))
                                        }
                                    }
                                    .padding(16)
                                }
                                .overlay(alignment: .bottom) { ProgressOverlay(progress: item.progress) }
                                .clipShape(.rect(cornerRadius: 22))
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
                                LinearGradient(colors: [.black.opacity(0.6), .clear, .clear, .black.opacity(0.5)],
                                               startPoint: .top, endPoint: .bottom)
                            }
                            .overlay(alignment: .topLeading) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(first.label ?? art.title).font(.title2.bold()).lineLimit(2)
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
                                        Text(item.label ?? art.title).font(.subheadline.weight(.medium)).lineLimit(1)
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
                ArtLoader(preview: first.preview) { art in
                    RemoteImage(url: art.backdrop ?? art.image)
                        .blur(radius: 40)
                        .overlay(Color.black.opacity(0.45))
                }
            }
            .clipShape(.rect(cornerRadius: 24))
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
