import SwiftUI

struct HomeView: View {
    @Environment(ProfileStore.self) private var profiles
    @Environment(AddonStore.self) private var store
    @Environment(WidgetStore.self) private var widgets
    @Environment(Ambient.self) private var ambient
    @State private var editing = false
    @State private var managingProfiles = false

    var body: some View {
        let list = widgets.widgets(store.addons)
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 30) {
                    if list.first?.style != .hero { Color.clear.frame(height: 90) }
                    ForEach(list) { WidgetView(widget: $0) }
                }
                .padding(.bottom, 32)
            }
            .ignoresSafeArea(edges: .top)
            .scrollEdgeEffectHidden(true, for: .top)
            .background(AmbientBackground(url: ambient.url, strength: 0.16))
            .overlay {
                if store.addons.isEmpty && !store.isLoading && widgets.custom == nil {
                    ContentUnavailableView("Žádný obsah", systemImage: "puzzlepiece.extension",
                                           description: Text("Přidej addon v Nastavení → Addony."))
                }
            }
            .refreshable {
                CatalogCache.clear()
                await store.reload()
            }
            // Pevně vpravo nahoře, neposouvá se s obsahem.
            .overlay(alignment: .topTrailing) {
                Menu {
                    // Nahoře profily (aktuální první), pod oddělovačem správa profilů a úprava domovské obrazovky.
                    Section("Ty") {
                        ForEach(orderedProfiles) { profile in
                            Button {
                                profiles.select(profile.id)
                            } label: {
                                Label(profile.name, systemImage: profile.id == profiles.currentID
                                      ? "person.crop.circle.fill" : "person.crop.circle")
                            }
                        }
                    }
                    Section {
                        Button("Spravovat profily", systemImage: "person.2") { managingProfiles = true }
                        Button("Upravit domovskou obrazovku", systemImage: "square.grid.2x2") { editing = true }
                    }
                } label: {
                    Image(systemName: "person.crop.circle")
                        .font(.title2)
                        .foregroundStyle(.white)
                        .frame(width: 48, height: 48)
                        .glassEffect(.regular.interactive(), in: .circle)
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .padding(.trailing, 16)
                .padding(.top, 4)
                .accessibilityLabel("Profil a úpravy")
            }
            .toolbar(.hidden, for: .navigationBar)
            // Editor přes celý displej, ale průsvitný jako okno vyhledávání.
            .fullScreenCover(isPresented: $editing) {
                WidgetEditorView()
                    .presentationBackground { GlassSheetBackground(url: ambient.url) }
            }
            .sheet(isPresented: $managingProfiles) {
                NavigationStack {
                    ProfilesView()
                        .scrollContentBackground(.hidden)
                        .containerBackground(.clear, for: .navigation)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("Zavřít", systemImage: "xmark") { managingProfiles = false }
                            }
                        }
                }
                .presentationBackground { GlassSheetBackground(url: ambient.url) }
            }
            .fuzeDestinations()
        }
    }

    private var orderedProfiles: [Profile] {
        profiles.profiles.filter { $0.id == profiles.currentID } + profiles.profiles.filter { $0.id != profiles.currentID }
    }
}

extension View {
    /// Společné cíle navigace pro Domů, Knihovnu a Hledat.
    func fuzeDestinations() -> some View {
        navigationDestination(for: MetaPreview.self) { DetailView(item: $0) }
            .navigationDestination(for: CatalogRoute.self) { CatalogGridView(route: $0) }
            .navigationDestination(for: TMDBPerson.self) { PersonView(person: $0) }
            .navigationDestination(for: PlaybackContext.self) { context in
                if context.item.type == WebDAVFile.type {
                    WebDAVResumeView(context: context)
                } else {
                    StreamsView(context: context).background(Color.fuzeBackground)
                }
            }
    }
}
