import SwiftUI
import AVFoundation

@main
struct FuzeApp: App {
    @State private var store = AddonStore()
    @State private var watch = WatchStore()

    init() {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(store)
                .environment(watch)
                .preferredColorScheme(.dark)
                .task { await store.reload() }
        }
    }
}
