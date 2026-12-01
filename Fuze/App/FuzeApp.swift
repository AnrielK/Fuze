import SwiftUI
import AVFoundation

@main
struct FuzeApp: App {
    @State private var store = AddonStore()
    @State private var watch = WatchStore()
    @State private var webdav = WebDAVStore()
    @State private var tmdb = TMDBSettings()
    @State private var widgets = WidgetStore()
    @State private var watchlist = WatchlistStore()
    @State private var ambient = Ambient()

    init() {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(store)
                .environment(watch)
                .environment(webdav)
                .environment(tmdb)
                .environment(widgets)
                .environment(watchlist)
                .environment(ambient)
                .preferredColorScheme(.dark)
                .task { await store.reload() }
        }
    }
}
