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
        // Přes celý displej jako editor widgetů: pod sklem prosvítá rozmazaný obsah
        // (klasické okno ho iOS ztmaví a sklo pak působí šedě).
        .fullScreenCover(isPresented: $searching) {
            SearchView()
                .presentationBackground { GlassSheetBackground(url: ambient.url) }
        }
    }
}
