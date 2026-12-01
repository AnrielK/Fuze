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
                    PosterCard(item: item.preview, width: 150, progress: item.progress)
                        .overlay(alignment: .topLeading) {
                            Text("\(index + 1)")
                                .font(.system(size: 54, weight: .black, design: .rounded))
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
                ItemLink(item: item) {
                    ArtLoader(preview: item.preview) { art in
                        VStack(alignment: .leading, spacing: 6) {
                            FramedImage(url: art.backdrop ?? art.image, ratio: 16 / 9)
                                .overlay(alignment: .bottom) { ProgressOverlay(progress: item.progress) }
                            Text(item.label ?? art.title).font(.subheadline.weight(.medium)).lineLimit(1)
                        }
                        .frame(width: 270)
                    }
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
                                    VStack(spacing: 2) {
                                        Text(item.label ?? art.title).font(.title2.bold()).lineLimit(1)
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
                                    Text(first.label ?? art.title).font(.title.bold()).lineLimit(2)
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
    let items: [WidgetItem]
    @State private var page = 0
    private let height: CGFloat = 580

    var body: some View {
        VStack(spacing: 14) {
            TabView(selection: $page) {
                ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                    ItemLink(item: item) {
                        ArtLoader(preview: item.preview) { ArtHeader(art: $0, height: height) }
                    }
                    .tag(index)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .frame(height: height)

            if items.count > 1 { PageDots(count: items.count, current: page) }
        }
        // Automatické listování; ruční posun odpočet restartuje.
        .task(id: page) {
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled, items.count > 1 else { return }
            withAnimation { page = (page + 1) % items.count }
        }
    }
}

// MARK: - Malé náhledy stylů pro editor

struct StylePreview: View {
    let style: WidgetStyle
    let items: [MetaPreview]

    private func url(_ index: Int, wide: Bool = false) -> URL? {
        guard index < items.count else { return nil }
        let item = items[index]
        return ((wide ? item.background : nil) ?? item.poster).flatMap(URL.init(string:))
    }

    private func name(_ index: Int) -> String { index < items.count ? items[index].name : " " }

    var body: some View {
        Group {
            switch style {
            case .hero:
                Color.clear.frame(height: 170)
                    .overlay { RemoteImage(url: url(0)) }
                    .overlay { LinearGradient(colors: [.clear, .black.opacity(0.8)], startPoint: .center, endPoint: .bottom) }
                    .overlay(alignment: .bottom) { Text(name(0)).font(.title3.weight(.heavy)).padding(10) }
                    .clipShape(.rect(cornerRadius: 14))
            case .spotlight:
                VStack(alignment: .leading, spacing: 6) {
                    Color.clear.frame(height: 110)
                        .overlay { RemoteImage(url: url(0, wide: true)) }
                        .overlay(alignment: .topLeading) { Text(name(0)).font(.headline).padding(8).shadow(radius: 4) }
                        .clipShape(.rect(cornerRadius: 10))
                    HStack(spacing: 6) {
                        ForEach(1..<4, id: \.self) { FramedImage(url: url($0, wide: true), ratio: 16 / 9, corner: 6) }
                    }
                }
                .padding(8)
                .background(.white.opacity(0.06), in: .rect(cornerRadius: 14))
            case .cinematic:
                HStack(spacing: 8) {
                    FramedImage(url: url(1, wide: true), ratio: 0.35, corner: 10)
                    Color.clear.frame(height: 130)
                        .overlay { RemoteImage(url: url(0, wide: true)) }
                        .overlay(alignment: .bottom) { Text(name(0)).font(.headline).padding(8).shadow(radius: 4) }
                        .clipShape(.rect(cornerRadius: 14))
                        .layoutPriority(1)
                    FramedImage(url: url(2, wide: true), ratio: 0.35, corner: 10)
                }
            case .wide:
                HStack(spacing: 8) {
                    ForEach(0..<2, id: \.self) { index in
                        FramedImage(url: url(index, wide: true), ratio: 16 / 9, corner: 10)
                            .overlay(alignment: .bottom) { ProgressView(value: 0.3 + Double(index) * 0.3).tint(.white).padding(6) }
                    }
                }
            case .classic, .numbered:
                HStack(spacing: 8) {
                    ForEach(0..<3, id: \.self) { index in
                        VStack(alignment: .leading, spacing: 2) {
                            FramedImage(url: url(index), corner: 10)
                                .overlay(alignment: .topLeading) {
                                    if style == .numbered {
                                        Text("\(index + 1)").font(.system(size: 30, weight: .black, design: .rounded))
                                            .shadow(radius: 4).padding(.leading, 6)
                                    }
                                }
                            Text(name(index)).font(.caption2).lineLimit(1)
                        }
                    }
                }
            case .cards:
                ZStack {
                    ForEach([2, 1, 0], id: \.self) { index in
                        FramedImage(url: url(index), corner: 12)
                            .frame(width: 92)
                            .rotationEffect(.degrees(Double(index - 1) * -9))
                            .offset(x: CGFloat(index - 1) * -46)
                            .shadow(radius: 6)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 160)
            }
        }
        .allowsHitTesting(false)
    }
}
