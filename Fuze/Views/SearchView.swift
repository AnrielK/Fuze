import SwiftUI

struct SearchView: View {
    @Environment(AddonStore.self) private var store
    @State private var text = ""
    @State private var query = ""

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 28) {
                    if !query.isEmpty {
                        ForEach(store.addons) { addon in
                            ForEach(addon.manifest.catalogs.filter(\.supportsSearch), id: \.self) { catalog in
                                CatalogRow(row: HomeRow(addon: addon, catalog: catalog), search: query)
                            }
                        }
                    }
                }
                .padding(.vertical)
            }
            .background(Color.fuzeBackground)
            .navigationTitle("Hledat")
            .searchable(text: $text, prompt: "Film nebo seriál")
            .onSubmit(of: .search) { query = text.trimmingCharacters(in: .whitespaces) }
            .onChange(of: text) { if text.isEmpty { query = "" } }
            .fuzeDestinations()
        }
    }
}
