import Foundation

/// Synchronizace nastavení, domovské obrazovky a rozkoukaných přes iCloud (key-value store).
/// Adresy addonů a přihlášení se nesynchronizují, mohou obsahovat tokeny.
///
/// Funguje jen tehdy, když je aplikace podepsaná s oprávněním iCloud key-value store.
/// Změny z jiného zařízení se převezmou při dalším spuštění, protože úložiště aplikace
/// si data načítají při startu.
@MainActor
enum CloudSync {
    static let enabledKey = "icloudSync"
    private static let pulledKey = "icloudPulledStamp"
    private static let stampKey = "fuzeSyncStamp"

    /// Co se synchronizuje.
    static let keys = [
        "homeWidgets", "watchlist", "watchEntries", "watchedKeys", "continueSource",
        "hdrPassthrough", "playerBufferMB", "imageQuality", "imageCacheMB", "imageCacheDays",
        "addonTimeout", "disabledAddons",
    ] + PlaybackPreferences.keys

    private static var observers: [NSObjectProtocol] = []
    private static var pending: Task<Void, Never>?
    private static var pushing = false

    static var isEnabled: Bool { UserDefaults.standard.bool(forKey: enabledKey) }

    /// Přihlášený účet iCloud (bez oprávnění aplikace se data stejně neuloží).
    static var isAvailable: Bool { FileManager.default.ubiquityIdentityToken != nil }

    static var localCount: Int {
        keys.filter { UserDefaults.standard.object(forKey: $0) != nil }.count
    }

    static var remoteCount: Int? {
        let store = NSUbiquitousKeyValueStore.default
        guard isAvailable, store.double(forKey: stampKey) > 0 else { return nil }
        return keys.filter { store.object(forKey: $0) != nil }.count
    }

    static var lastSync: Date? {
        let stamp = UserDefaults.standard.double(forKey: pulledKey)
        return stamp > 0 ? Date(timeIntervalSince1970: stamp) : nil
    }

    /// Volá se před vytvořením úložišť: převezme novější data z iCloudu.
    static func pullAtLaunch() {
        guard isEnabled else { return }
        let store = NSUbiquitousKeyValueStore.default
        store.synchronize()
        let remote = store.double(forKey: stampKey)
        guard remote > UserDefaults.standard.double(forKey: pulledKey) else { return }
        pushing = true
        for key in keys {
            if let value = store.object(forKey: key) { UserDefaults.standard.set(value, forKey: key) }
        }
        UserDefaults.standard.set(remote, forKey: pulledKey)
        pushing = false
    }

    /// Sleduje změny a průběžně je odesílá.
    static func start() {
        guard observers.isEmpty else { return }
        observers.append(NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated { schedulePush() }
        })
        if isEnabled { NSUbiquitousKeyValueStore.default.synchronize() }
    }

    static func setEnabled(_ value: Bool) {
        UserDefaults.standard.set(value, forKey: enabledKey)
        if value {
            let store = NSUbiquitousKeyValueStore.default
            store.synchronize()
            // Zařízení, které se připojí jako druhé, nejdřív převezme data z iCloudu.
            if store.double(forKey: stampKey) > UserDefaults.standard.double(forKey: pulledKey) {
                pullAtLaunch()
            } else {
                push()
            }
        }
    }

    private static func schedulePush() {
        guard isEnabled, !pushing else { return }
        pending?.cancel()
        pending = Task {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            push()
        }
    }

    static func push() {
        guard isEnabled else { return }
        let store = NSUbiquitousKeyValueStore.default
        pushing = true
        defer { pushing = false }
        for key in keys {
            if let value = UserDefaults.standard.object(forKey: key) {
                store.set(value, forKey: key)
            } else {
                store.removeObject(forKey: key)
            }
        }
        let stamp = Date.now.timeIntervalSince1970
        store.set(stamp, forKey: stampKey)
        UserDefaults.standard.set(stamp, forKey: pulledKey)
        store.synchronize()
    }
}
