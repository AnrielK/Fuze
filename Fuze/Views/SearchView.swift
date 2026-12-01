import SwiftUI

struct SearchView: View {
    @Environment(AddonStore.self) private var store
    @State private var text = ""
    @State private var query = ""

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 24) {
                    if !query.isEmpty {
                        ForEach(store.addons) { addon in
                            ForEach(addon.manifest.catalogs.filter(\.supportsSearch), id: \.self) { catalog in
                                CatalogRow(title: "\(catalog.name ?? catalog.id) · \(addon.manifest.name)",
                                           addon: addon, catalog: catalog, search: query)
                            }
                        }
                    }
                }
                .padding(.vertical)
            }
            .navigationTitle("Hledat")
            .searchable(text: $text, prompt: "Film nebo seriál")
            .onSubmit(of: .search) { query = text.trimmingCharacters(in: .whitespaces) }
            .onChange(of: text) { if text.isEmpty { query = "" } }
            .navigationDestination(for: MetaPreview.self) { DetailView(item: $0) }
        }
    }
}
