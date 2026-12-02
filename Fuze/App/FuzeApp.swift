import SwiftUI
import AVFoundation

/// Aplikace je na výšku, jen přehrávač se smí otáčet.
final class AppDelegate: NSObject, UIApplicationDelegate {
    @MainActor static var orientations: UIInterfaceOrientationMask = .portrait

    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        MainActor.assumeIsolated { Self.orientations }
    }
}

enum OrientationLock {
    @MainActor static func set(_ mask: UIInterfaceOrientationMask) {
        AppDelegate.orientations = mask
        for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
            for window in scene.windows {
                var controller = window.rootViewController
                while let current = controller {
                    current.setNeedsUpdateOfSupportedInterfaceOrientations()
                    controller = current.presentedViewController
                }
            }
            if mask == .portrait {
                scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait)) { _ in }
            }
        }
    }
}

@main
struct FuzeApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var store: AddonStore
    @State private var watch: WatchStore
    @State private var webdav = WebDAVStore()
    @State private var tmdb = TMDBSettings()
    @State private var widgets: WidgetStore
    @State private var watchlist: WatchlistStore
    @State private var ambient = Ambient()
    @State private var trakt = TraktService()
    @Environment(\.scenePhase) private var scenePhase

    init() {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        // Data z iCloudu se převezmou dřív, než si je úložiště načtou.
        CloudSync.pullAtLaunch()
        _store = State(initialValue: AddonStore())
        _watch = State(initialValue: WatchStore())
        _widgets = State(initialValue: WidgetStore())
        _watchlist = State(initialValue: WatchlistStore())
        CloudSync.start()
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
