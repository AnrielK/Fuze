import SwiftUI

struct PosterCard: View {
    let item: MetaPreview

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            AsyncImage(url: item.poster.flatMap(URL.init(string:))) { image in
                image.resizable().scaledToFill()
            } placeholder: {
                Rectangle().fill(.quaternary).overlay(Image(systemName: "film"))
            }
            .frame(width: 120, height: 180)
            .clipShape(.rect(cornerRadius: 14))

            Text(item.name).font(.caption).lineLimit(1)
        }
        .frame(width: 120)
    }
}

struct CatalogRow: View {
    let title: String
    let addon: Addon
    let catalog: Manifest.Catalog
    var search: String? = nil

    @State private var items: [MetaPreview] = []
    @State private var error: String?
    @State private var loaded = false

    var body: some View {
        VStack(alignment: .leading) {
            if !(search != nil && loaded && items.isEmpty && error == nil) {
                Text(title).font(.headline).padding(.horizontal)
                if let error {
                    Text(error).font(.caption).foregroundStyle(.secondary).padding(.horizontal)
                } else if !loaded {
                    ProgressView().frame(maxWidth: .infinity, minHeight: 180)
                } else {
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(spacing: 12) {
                            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                                NavigationLink(value: item) { PosterCard(item: item) }
                                    .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal)
                    }
                }
            }
        }
        .task(id: search) { await load() }
    }

    private func load() async {
        loaded = false
        error = nil
        do {
            items = try await AddonClient.catalog(base: addon.base, type: catalog.type, id: catalog.id, search: search)
        } catch {
            if Task.isCancelled { return }
            self.error = error.localizedDescription
        }
        loaded = true
    }
}
