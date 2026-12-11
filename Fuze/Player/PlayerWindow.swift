import SwiftUI

/// Přehrávač ve vlastním okně nad aplikací. Nesmí být vnořený v listu (streamy jsou
/// `.sheet`): po otočení na šířku se list na velkých iPhonech přepne do jiného stylu,
/// UIKit ho znovu zobrazí a všechno, co z něj bylo otevřené, zavře – i přehrávač.
@MainActor
final class PlayerWindow {
    static let shared = PlayerWindow()
    private var window: UIWindow?

    func present(_ playback: Playback, addons: AddonStore, watch: WatchStore, trakt: TraktService, tmdb: TMDBSettings) {
        guard window == nil,
              let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState == .foregroundActive })
                ?? UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first
        else { return }
        let root = PlayerScreen(playback: playback)
            .environment(addons)
            .environment(watch)
            .environment(trakt)
            .environment(tmdb)
            .environment(\.closePlayer, ClosePlayerAction { [weak self] in self?.close() })
            .preferredColorScheme(.dark)
        let controller = PlayerHostingController(rootView: AnyView(root))
        controller.view.backgroundColor = .black
        let window = UIWindow(windowScene: scene)
        window.windowLevel = .normal + 1
        window.rootViewController = controller
        window.alpha = 0
        window.makeKeyAndVisible()
        self.window = window
        UIView.animate(withDuration: 0.25) { window.alpha = 1 }
    }

    func close() {
        guard let window else { return }
        UIView.animate(withDuration: 0.2, animations: { window.alpha = 0 }) { _ in
            // Odebrání obsahu spustí onDisappear přehrávače (uložení pozice, zastavení).
            window.rootViewController = nil
            window.isHidden = true
            self.window = nil
        }
    }
}

/// Přehrávač se smí otáčet, skryje indikátor plochy.
private final class PlayerHostingController: UIHostingController<AnyView> {
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .allButUpsideDown }
    override var prefersHomeIndicatorAutoHidden: Bool { true }
}

struct ClosePlayerAction {
    let action: () -> Void
    init(_ action: @escaping () -> Void) { self.action = action }
    func callAsFunction() { action() }
}

private struct ClosePlayerKey: EnvironmentKey {
    static let defaultValue: ClosePlayerAction? = nil
}

extension EnvironmentValues {
    /// Zavření přehrávače ve vlastním okně (jinak `dismiss`).
    var closePlayer: ClosePlayerAction? {
        get { self[ClosePlayerKey.self] }
        set { self[ClosePlayerKey.self] = newValue }
    }
}

/// `.playerPresentation(item: $playing)`: nastavený Playback se otevře v okně přehrávače.
private struct PlayerPresentation: ViewModifier {
    @Binding var item: Playback?
    @Environment(AddonStore.self) private var addons
    @Environment(WatchStore.self) private var watch
    @Environment(TraktService.self) private var trakt
    @Environment(TMDBSettings.self) private var tmdb

    func body(content: Content) -> some View {
        content.onChange(of: item?.id) {
            guard let playback = item else { return }
            item = nil
            PlayerWindow.shared.present(playback, addons: addons, watch: watch, trakt: trakt, tmdb: tmdb)
        }
    }
}

extension View {
    func playerPresentation(item: Binding<Playback?>) -> some View {
        modifier(PlayerPresentation(item: item))
    }
}
