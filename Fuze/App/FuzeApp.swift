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
        // Odstraněné překladače (Google, offline model) → výchozí překlad v zařízení.
        let engineKey = PlaybackPreferences.translateEngineKey
        if let engine = UserDefaults.standard.string(forKey: engineKey),
           PlaybackPreferences.TranslationEngine(rawValue: engine) == nil {
            UserDefaults.standard.removeObject(forKey: engineKey)
        }
        // Offline překlad byl odstraněn: stažené modely (stovky MB) se smažou.
        Task.detached(priority: .background) {
            try? FileManager.default.removeItem(at: URL.applicationSupportDirectory.appending(path: "Models"))
            try? FileManager.default.removeItem(at: URL.cachesDirectory.appending(path: "AddressPlans"))
        }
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
