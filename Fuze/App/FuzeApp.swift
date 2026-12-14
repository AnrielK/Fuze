import SwiftUI
import AVFoundation

/// Aplikace je na výšku, jen přehrávač se smí otáčet.
final class AppDelegate: NSObject, UIApplicationDelegate {
    @MainActor static var orientations: UIInterfaceOrientationMask = .portrait

    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        MainActor.assumeIsolated { Self.orientations }
    }

    /// Systém aplikaci probudil kvůli dokončenému stahování offline modelu.
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        guard identifier == ModelDownloader.identifier else { return completionHandler() }
        MainActor.assumeIsolated { _ = OfflineModelStore.shared }
        ModelDownloader.shared.backgroundCompletion = completionHandler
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
            // Jen na výšku / jen na šířku: otočit hned, nečekat na pohyb telefonu.
            if mask == .portrait || mask == .landscape {
                scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { _ in }
            }
        }
    }
}

@main
struct FuzeApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var profiles: ProfileStore
    @State private var webdav = WebDAVStore()
    @State private var tmdb = TMDBSettings()
    @State private var ambient = Ambient()

    init() {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        // Data z iCloudu se převezmou dřív, než si je úložiště načtou.
        CloudSync.pullAtLaunch()
        _profiles = State(initialValue: ProfileStore.shared)
        CloudSync.start()
        // Napojí se na případné stahování offline modelu z minulého spuštění.
        _ = OfflineModelStore.shared
    }

    var body: some Scene {
        WindowGroup {
            ZStack {
                // Po přepnutí profilu se obsah i jeho úložiště vytvoří znovu.
                ProfileScope()
                    .id(profiles.currentID)
                if profiles.needsSelection {
                    ProfilePickerView().transition(.opacity)
                }
            }
            .environment(profiles)
            .environment(webdav)
            .environment(tmdb)
            .environment(ambient)
            .preferredColorScheme(.dark)
            // Velikost textu podle iOS; největší přístupnostní velikosti by rozbily řady plakátů.
            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        }
    }
}

/// Úložiště jednoho profilu.
private struct ProfileScope: View {
    @State private var store = AddonStore()
    @State private var watch = WatchStore()
    @State private var widgets = WidgetStore()
    @State private var watchlist = WatchlistStore()
    @State private var trakt = TraktService()
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        RootView()
            .environment(store)
            .environment(watch)
            .environment(widgets)
            .environment(watchlist)
            .environment(trakt)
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
