import SwiftUI

struct HomeView: View {
    @Environment(AddonStore.self) private var store
    @Environment(WatchStore.self) private var watch

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 24) {
                    ContinueRow()
                    ForEach(store.addons) { addon in
                        ForEach(addon.manifest.catalogs.filter { !$0.requiresInput }, id: \.self) { catalog in
                            CatalogRow(title: "\(catalog.name ?? catalog.id) · \(addon.manifest.name)",
                                       addon: addon, catalog: catalog)
                        }
                    }
                }
                .padding(.vertical)
            }
            .overlay {
                if store.addons.isEmpty && watch.entries.isEmpty {
                    if store.isLoading {
                        ProgressView()
                    } else {
                        ContentUnavailableView("Žádný obsah", systemImage: "puzzlepiece.extension",
                                               description: Text("Přidej addon na kartě Addony."))
                    }
                }
            }
            .refreshable { await store.reload() }
            .navigationTitle("Fuze")
            .navigationDestination(for: MetaPreview.self) { DetailView(item: $0) }
            .navigationDestination(for: PlaybackContext.self) { context in
                if context.item.type == WebDAVFile.type {
                    WebDAVResumeView(context: context)
                } else {
                    StreamsView(context: context)
                }
            }
        }
    }
}
