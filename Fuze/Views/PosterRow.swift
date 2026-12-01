import SwiftUI

struct PosterCard: View {
    let item: MetaPreview
    /// Bez šířky se karta přizpůsobí buňce mřížky.
    var width: CGFloat? = 140
    var progress: Double? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Color.clear
                .aspectRatio(2 / 3, contentMode: .fit)
                .overlay {
                    AsyncImage(url: item.poster.flatMap(URL.init(string:))) { $0.resizable().scaledToFill() } placeholder: {
                        Rectangle().fill(.white.opacity(0.08))
                            .overlay(Image(systemName: "film").foregroundStyle(.secondary))
                    }
                }
                .overlay(alignment: .bottom) {
                    if let progress { ProgressView(value: progress).tint(.white).padding(8) }
                }
                .clipShape(.rect(cornerRadius: 16))
            Text(item.name).font(.subheadline.weight(.medium)).lineLimit(1)
            Text(item.year ?? " ").font(.caption).foregroundStyle(.secondary)
        }
        .frame(width: width)
    }
}

struct CatalogRow: View {
    let row: HomeRow
    var search: String? = nil

    @State private var items: [MetaPreview] = []
    @State private var error: String?
    @State private var loaded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !(loaded && items.isEmpty && error == nil) {
                SectionHeader(title: row.title, subtitle: row.subtitle,
                              route: items.isEmpty ? nil : CatalogRoute(row: row, search: search))
                if let error {
                    Text(error).font(.caption).foregroundStyle(.secondary).padding(.horizontal)
                } else if !loaded {
                    ProgressView().frame(maxWidth: .infinity, minHeight: 250)
                } else {
                    ScrollView(.horizontal) {
                        LazyHStack(alignment: .top, spacing: 14) {
                            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                                NavigationLink(value: item) { PosterCard(item: item) }
                                    .buttonStyle(.plain)
                            }
                        }
                    }
                    .scrollIndicators(.hidden)
                    .contentMargins(.horizontal, 16, for: .scrollContent)
                }
            }
        }
        .task(id: search) { await load() }
    }

    private func load() async {
        loaded = false
        error = nil
        do {
            items = try await AddonClient.catalog(base: row.addon.base, type: row.catalog.type,
                                                  id: row.catalog.id, search: search)
        } catch {
            if Task.isCancelled { return }
            self.error = error.localizedDescription
        }
        loaded = true
    }
}

/// Celý katalog v mřížce, další stránky se načítají při posunu.
struct CatalogGridView: View {
    let route: CatalogRoute

    @State private var items: [MetaPreview] = []
    @State private var exhausted = false
    @State private var loading = false
    @State private var error: String?

    var body: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 105), spacing: 12)], spacing: 18) {
                ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                    NavigationLink(value: item) { PosterCard(item: item, width: nil) }
                        .buttonStyle(.plain)
                        .onAppear {
                            if index == items.count - 1 { Task { await loadMore() } }
                        }
                }
            }
            .padding()
            if loading { ProgressView().padding() }
        }
        .overlay {
            if let error, items.isEmpty {
                ContentUnavailableView("Nelze načíst", systemImage: "exclamationmark.triangle", description: Text(error))
            }
        }
        .background(Color.fuzeBackground)
        .navigationTitle(route.row.title)
        .task { if items.isEmpty { await loadMore() } }
    }

    private func loadMore() async {
        guard !loading, !exhausted else { return }
        loading = true
        defer { loading = false }
        do {
            let page = try await AddonClient.catalog(base: route.row.addon.base, type: route.row.catalog.type,
                                                     id: route.row.catalog.id, search: route.search,
                                                     skip: items.isEmpty ? nil : items.count)
            let known = Set(items.map(\.id))
            let fresh = page.filter { !known.contains($0.id) }
            if fresh.isEmpty || !route.row.catalog.supportsSkip { exhausted = true }
            items += fresh
        } catch {
            if Task.isCancelled { return }
            if items.isEmpty { self.error = error.localizedDescription }
            exhausted = true
        }
    }
}
