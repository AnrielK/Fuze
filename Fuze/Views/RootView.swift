import SwiftUI

struct RootView: View {
    var body: some View {
        TabView {
            Tab("Domů", systemImage: "house") { HomeView() }
            Tab("Addony", systemImage: "puzzlepiece.extension") { AddonsView() }
            Tab(role: .search) { SearchView() }
        }
        .tabBarMinimizeBehavior(.onScrollDown)
    }
}
