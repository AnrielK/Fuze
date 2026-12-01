import SwiftUI

struct RootView: View {
    private enum Section: Hashable { case home, library, settings, search }

    @State private var selection = Section.home
    @State private var previous = Section.home
    @State private var searching = false
    @Environment(Ambient.self) private var ambient

    var body: some View {
        TabView(selection: $selection) {
            Tab("Domů", systemImage: "house.fill", value: .home) { HomeView() }
            Tab("Knihovna", systemImage: "rectangle.stack.fill", value: .library) { LibraryView() }
            Tab("Nastavení", systemImage: "gearshape", value: .settings) { SettingsView() }
            // Hledání se otevírá jako modální okno nad aktuální záložkou.
            Tab(value: .search, role: .search) { Color.fuzeBackground }
        }
        .onChange(of: selection) { old, new in
            if new == .search {
                selection = old == .search ? previous : old
                searching = true
            } else {
                previous = new
            }
        }
        .sheet(isPresented: $searching) {
            SearchView()
                .presentationDetents([.large])
                // Poloprůhledné: pod oknem prosvítá obsah.
                .presentationBackground {
                    ZStack {
                        Rectangle().fill(.ultraThinMaterial)
                        AmbientBackground(url: ambient.url, strength: 0.22, base: .clear)
                        Color(white: 0.15).opacity(0.35)
                    }
                    // Jemný světlý okraj jako u skla.
                    .overlay {
                        ContainerRelativeShape().strokeBorder(.white.opacity(0.18), lineWidth: 1)
                    }
                    .ignoresSafeArea()
                }
        }
    }
}
