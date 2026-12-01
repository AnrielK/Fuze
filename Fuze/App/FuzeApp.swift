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
    @State private var trakt = TraktService()
    @Environment(\.scenePhase) private var scenePhase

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
                .environment(trakt)
                .preferredColorScheme(.dark)
                .task {
                    watch.onManualChange = { [trakt] context, watched in trakt.setWatched(watched, context) }
                    await store.reload()
                    await trakt.sync(watch: watch, store: store)
                }
                .onChange(of: scenePhase) {
                    if scenePhase == .active { Task { await trakt.sync(watch: watch, store: store) } }
                }
        }
    }
}
