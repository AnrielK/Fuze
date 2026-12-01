import SwiftUI

struct HomeView: View {
    @Environment(AddonStore.self) private var store
    @Environment(WatchStore.self) private var watch
    @Environment(HomeLayout.self) private var layout
    @State private var editing = false

    private var visible: [HomeRow] {
        layout.arranged(HomeRow.all(store.addons)).filter { !layout.hidden.contains($0.id) }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 28) {
                    if let hero = layout.hero(in: visible) {
                        HeroCarousel(row: hero).id(hero.id)
                    } else {
                        Color.clear.frame(height: 110)
                    }
                    ContinueRow()
                    ForEach(visible) { CatalogRow(row: $0) }
                }
                .padding(.bottom, 32)
            }
            .ignoresSafeArea(edges: .top)
            .scrollEdgeEffectHidden(true, for: .top)
            .background(Color.fuzeBackground)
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
            .toolbar {
                Button("Upravit domovskou obrazovku", systemImage: "slider.horizontal.3") { editing = true }
            }
            .navigationBarTitleDisplayMode(.inline)
            .sheet(isPresented: $editing) { HomeEditorView() }
            .fuzeDestinations()
        }
    }
}

extension View {
    /// Společné cíle navigace pro Domů a Hledat.
    func fuzeDestinations() -> some View {
        navigationDestination(for: MetaPreview.self) { DetailView(item: $0) }
            .navigationDestination(for: CatalogRoute.self) { CatalogGridView(route: $0) }
            .navigationDestination(for: PlaybackContext.self) { context in
                if context.item.type == WebDAVFile.type {
                    WebDAVResumeView(context: context)
                } else {
                    StreamsView(context: context)
                }
            }
    }
}

struct HomeEditorView: View {
    @Environment(AddonStore.self) private var store
    @Environment(HomeLayout.self) private var layout
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let rows = layout.arranged(HomeRow.all(store.addons))
        NavigationStack {
            List {
                Section("Hlavní banner") {
                    Picker("Katalog", selection: Binding(get: { layout.heroID ?? "" },
                                                         set: { layout.setHero($0.isEmpty ? nil : $0) })) {
                        Text("Automaticky").tag("")
                        Text("Vypnuto").tag(HomeLayout.none)
                        ForEach(rows) { Text($0.title).tag($0.id) }
                    }
                }
                Section {
                    ForEach(rows) { row in
                        Toggle(isOn: Binding(get: { !layout.hidden.contains(row.id) },
                                             set: { layout.setVisible($0, row.id) })) {
                            VStack(alignment: .leading) {
                                Text(row.title)
                                Text(row.subtitle).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .onMove { layout.move(rows, from: $0, to: $1) }
                } header: {
                    Text("Řady")
                } footer: {
                    Text("Pořadí změníš přetažením.")
                }
                Section {
                    Button("Obnovit výchozí", role: .destructive) { layout.reset() }
                }
            }
            .environment(\.editMode, .constant(.active))
            .navigationTitle("Domovská obrazovka")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Hotovo") { dismiss() } }
            }
        }
    }
}
