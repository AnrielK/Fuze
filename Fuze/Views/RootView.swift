import SwiftUI

struct RootView: View {
    var body: some View {
        TabView {
            Tab("Domů", systemImage: "house") { HomeView() }
            Tab("Soubory", systemImage: "externaldrive.connected.to.line.below") { WebDAVView() }
            Tab("Addony", systemImage: "puzzlepiece.extension") { AddonsView() }
            Tab("Nastavení", systemImage: "gearshape") { SettingsView() }
            Tab(role: .search) { SearchView() }
        }
        .tabBarMinimizeBehavior(.onScrollDown)
    }
}
