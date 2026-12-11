import CFNetwork
import Foundation

#if TORRENT_ENGINE
@_silgen_name("TorrentStart") private func TorrentStart(_ dir: UnsafePointer<CChar>) -> Int32
@_silgen_name("TorrentStop") private func TorrentStop()
@_silgen_name("TorrentDropAll") private func TorrentDropAll()
@_silgen_name("TorrentStatus") private func TorrentStatus(_ hash: UnsafePointer<CChar>) -> UnsafeMutablePointer<CChar>?
#endif

/// Vestavěný torrentový klient (Go knihovna z TorrentEngine/, anacrolix/torrent).
/// Běží jen s otevřenou aplikací (a v obrazu v obraze); stahuje jen to, co přehrávač čte.
/// Data jsou v mezipaměti aplikace a mažou se po zavření přehrávače.
enum TorrentEngine {
    enum Source: String, CaseIterable, Identifiable {
        case builtIn, torbox
        var id: String { rawValue }
        var title: String { self == .builtIn ? "V telefonu" : "TorBox" }
    }

    static let sourceKey = "torrentSource"
    static let enabledKey = "torrentBuiltInEnabled"
    static let vpnOnlyKey = "torrentVPNOnly"

    /// Pojistka: vestavěný klient stahuje jen se zapnutou VPN.
    static var vpnOnly: Bool { UserDefaults.standard.bool(forKey: vpnOnlyKey) }

    /// Běží VPN? (Systémová nastavení sítě mají rozhraní VPN: utun/ipsec/ppp/tap/tun.)
    static var isVPNActive: Bool {
        guard let settings = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any],
              let scoped = settings["__SCOPED__"] as? [String: Any] else { return false }
        return scoped.keys.contains { key in
            ["utun", "ipsec", "ppp", "tap", "tun"].contains { key.lowercased().hasPrefix($0) }
        }
    }

    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static let vpnMessage = "Torrenty jen přes VPN: VPN není zapnutá. Zapni ji a spusť torrent znovu "
        + "(pojistku vypneš v Nastavení → Torrenty)."

    /// Je engine přeložený do aplikace (jen pro zařízení, ne simulátor)?
    static var isAvailable: Bool {
        #if TORRENT_ENGINE
        true
        #else
        false
        #endif
    }

    /// Vestavěný klient zapnutý v Nastavení → Torrenty.
    static var isEnabled: Bool {
        isAvailable && (UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true)
    }

    /// Čím se torrenty přehrají: TorBox (je-li klíč a zvolený), jinak vestavěný klient.
    static var source: Source? {
        let chosen = Source(rawValue: UserDefaults.standard.string(forKey: sourceKey) ?? "") ?? .torbox
        if chosen == .torbox, TorBox.isConfigured { return .torbox }
        if isEnabled { return .builtIn }
        return TorBox.isConfigured ? .torbox : nil
    }

    /// Dají se torrenty přehrát vůbec?
    static var canPlay: Bool { source != nil }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var port: Int32 = 0

    static var dataDirectory: URL {
        URL.cachesDirectory.appending(path: "torrents", directoryHint: .isDirectory)
    }

    /// Spustí klienta (jednou) a vrátí port místního serveru.
    private static func start() throws -> Int32 {
        #if TORRENT_ENGINE
        lock.lock()
        defer { lock.unlock() }
        if port > 0 { return port }
        try? FileManager.default.createDirectory(at: dataDirectory, withIntermediateDirectories: true)
        let result = dataDirectory.path.withCString { TorrentStart($0) }
        guard result > 0 else { throw TorBox.Failure.message("torrentový klient se nespustil") }
        port = result
        return result
        #else
        throw TorBox.Failure.message("vestavěný torrentový klient v této verzi není")
        #endif
    }

    /// `fuze-torrent://<hash>?…` → `http://127.0.0.1:<port>/stream/<hash>?…`
    static func localURL(for url: URL) throws -> URL {
        if vpnOnly && !isVPNActive { throw Failure(message: vpnMessage) }
        let port = try start()
        guard let hash = url.host(), var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw TorBox.Failure.message("neplatný torrent")
        }
        components.scheme = "http"
        components.host = "127.0.0.1"
        components.port = Int(port)
        components.path = "/stream/\(hash)"
        guard let local = components.url else { throw TorBox.Failure.message("neplatný torrent") }
        return local
    }

    struct Status: Decodable {
        let state: String
        let name: String?
        let peers: Int?
        let seeds: Int?
        let bytes: Int64?
    }

    /// Stav torrentu (připojování, počet peerů, stažená data).
    static func status(hash: String) -> Status? {
        #if TORRENT_ENGINE
        guard port > 0, let raw = hash.withCString({ TorrentStatus($0) }) else { return nil }
        defer { free(raw) }
        return try? JSONDecoder().decode(Status.self, from: Data(String(cString: raw).utf8))
        #else
        return nil
        #endif
    }

    /// Po zavření přehrávače: zastavit torrenty a smazat stažená data.
    static func stopAll() {
        #if TORRENT_ENGINE
        guard port > 0 else { return }
        TorrentDropAll()
        let dir = dataDirectory
        Task.detached(priority: .background) {
            try? await Task.sleep(for: .seconds(2))
            try? FileManager.default.removeItem(at: dir)
        }
        #endif
    }
}
