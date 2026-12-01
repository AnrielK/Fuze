import SwiftUI
import AVFoundation

@main
struct FuzeApp: App {
    @State private var store = AddonStore()
    @State private var watch = WatchStore()
    @State private var webdav = WebDAVStore()
    @State private var tmdb = TMDBSettings()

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
                .preferredColorScheme(.dark)
                .task { await store.reload() }
        }
    }
}
