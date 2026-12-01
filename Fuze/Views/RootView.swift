import SwiftUI

struct RootView: View {
    var body: some View {
        TabView {
            Tab("Domů", systemImage: "house.fill") { HomeView() }
            Tab("Knihovna", systemImage: "rectangle.stack.fill") { LibraryView() }
            Tab("Nastavení", systemImage: "gearshape") { SettingsView() }
            Tab(role: .search) { SearchView() }
        }
        .tabBarMinimizeBehavior(.onScrollDown)
    }
}
