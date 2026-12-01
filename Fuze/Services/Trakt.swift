import Foundation
import Observation
import OSLog

/// Titul, jak ho chápe Trakt: IMDb ID, u dílu ještě série a číslo.
struct TraktTarget: Hashable {
    let imdb: String
    let season: Int?
    let episode: Int?

    init(imdb: String, season: Int? = nil, episode: Int? = nil) {
        self.imdb = imdb
        self.season = season
        self.episode = episode
    }

    init?(_ context: PlaybackContext) {
        guard let imdb = TMDBClient.imdbID(in: context.item.id) ?? TMDBClient.imdbID(in: context.videoID) else { return nil }
        self.imdb = imdb
        if context.item.type == "series" {
            // ID dílu bývá ve tvaru `…:série:díl`.
            let parts = context.videoID.split(separator: ":").compactMap { Int($0) }
            guard let season = context.season ?? (parts.count >= 2 ? parts[parts.count - 2] : nil),
                  let episode = context.episode ?? parts.last else { return nil }
            self.season = season
            self.episode = episode
        } else if context.item.type == "movie" {
            season = nil
            episode = nil
        } else {
            return nil
        }
    }

    /// Klíč do množiny zhlédnutých z Traktu.
    var key: String {
        if let season, let episode { return "ep|\(imdb)|\(season)|\(episode)" }
        return "movie|\(imdb)"
    }

    fileprivate var body: [String: Any] {
        if let season, let episode {
            return ["show": ["ids": ["imdb": imdb]], "episode": ["season": season, "number": episode]]
        }
        return ["movie": ["ids": ["imdb": imdb]]]
    }

    fileprivate var historyBody: [String: Any] {
        if let season, let episode {
            return ["shows": [["ids": ["imdb": imdb],
                               "seasons": [["number": season, "episodes": [["number": episode]]]]]]]
        }
        return ["movies": [["ids": ["imdb": imdb]]]]
    }
}

enum TraktError: LocalizedError {
    case missingClient
    case status(Int)
    case denied
    case expired

    var errorDescription: String? {
        switch self {
        case .missingClient: "Chybí Client ID a Client Secret aplikace Trakt."
        case .status(let code): "Trakt vrátil chybu \(code)."
        case .denied: "Přihlášení bylo zamítnuto."
        case .expired: "Kód vypršel, zkus to znovu."
        }
    }
}

/// Přihlášení přes kód zařízení, scrobbling, historie a synchronizace zhlédnutých a rozkoukaných.
@MainActor
@Observable
final class TraktService {
    struct Client: Codable, Equatable {
        var id: String
        var secret: String
    }

    struct Token: Codable {
        var access: String
        var refresh: String
        var expires: Date
    }

    struct DeviceCode: Decodable {
        let deviceCode: String
        let userCode: String
        let verificationURL: String
        let expiresIn: Int
        let interval: Int

        enum CodingKeys: String, CodingKey {
            case deviceCode = "device_code", userCode = "user_code", verificationURL = "verification_url"
            case expiresIn = "expires_in", interval
        }
    }

    private static let clientKey = "traktClient"
    private static let tokenKey = "traktToken"
    private static let userKey = "traktUser"
    private static let syncKey = "traktLastSync"
    private static let resolvedKey = "traktResolved"
    private static let api = "https://api.trakt.tv"
    private static let log = Logger(subsystem: "com.anrielk.fuze", category: "trakt")

    /// Klíče zabudované při sestavení (Local.xcconfig nebo tajemství v CI).
    static let builtInClient: Client? = {
        let info = Bundle.main.infoDictionary
        guard let id = info?["TraktClientID"] as? String, let secret = info?["TraktClientSecret"] as? String,
              !id.isEmpty, !secret.isEmpty, !id.hasPrefix("$(") else { return nil }
        return Client(id: id, secret: secret)
    }()

    private(set) var client: Client?
    private(set) var token: Token?
    private(set) var username: String?
    private(set) var lastSync: Date?
    private(set) var syncing = false
    var syncError: String?

    @ObservationIgnored private var resolved: [String: MetaPreview]

    var isConnected: Bool { token != nil }
    var usesBuiltInClient: Bool { client != nil && client == Self.builtInClient }

    init() {
        client = Keychain.read(Self.clientKey).flatMap { try? JSONDecoder().decode(Client.self, from: $0) }
            ?? Self.builtInClient
        token = Keychain.read(Self.tokenKey).flatMap { try? JSONDecoder().decode(Token.self, from: $0) }
        username = UserDefaults.standard.string(forKey: Self.userKey)
        lastSync = UserDefaults.standard.object(forKey: Self.syncKey) as? Date
        resolved = UserDefaults.standard.data(forKey: Self.resolvedKey)
            .flatMap { try? JSONDecoder().decode([String: MetaPreview].self, from: $0) } ?? [:]
    }

    // MARK: Klíče aplikace a přihlášení

    func saveClient(id: String, secret: String) -> Bool {
        let value = Client(id: id.trimmingCharacters(in: .whitespacesAndNewlines),
                           secret: secret.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !value.id.isEmpty, !value.secret.isEmpty, let data = try? JSONEncoder().encode(value) else { return false }
        client = value
        return Keychain.write(data, for: Self.clientKey)
    }

    func removeClient() {
        disconnectLocally()
        Keychain.delete(Self.clientKey)
        client = Self.builtInClient
    }

    func requestCode() async throws -> DeviceCode {
        guard let client else { throw TraktError.missingClient }
        let data = try await send("POST", "/oauth/device/code", body: ["client_id": client.id], authorized: false)
        return try JSONDecoder().decode(DeviceCode.self, from: data)
    }

    /// Čeká, až uživatel kód potvrdí na trakt.tv.
    func waitForApproval(_ code: DeviceCode) async throws {
        guard let client else { throw TraktError.missingClient }
        var interval = max(code.interval, 1)
        let deadline = Date.now.addingTimeInterval(TimeInterval(code.expiresIn))
        while Date.now < deadline {
            try await Task.sleep(for: .seconds(interval))
            let (data, status) = try await raw("POST", "/oauth/device/token",
                                               body: ["code": code.deviceCode, "client_id": client.id,
                                                      "client_secret": client.secret], authorized: false)
            switch status {
            case 200:
                try store(tokenData: data)
                await loadUser()
                return
            case 400: continue
            case 429: interval += 1
            case 418: throw TraktError.denied
            case 404, 409, 410: throw TraktError.expired
            default: throw TraktError.status(status)
            }
        }
        throw TraktError.expired
    }

    func disconnect() async {
        if let token, let client {
            _ = try? await raw("POST", "/oauth/revoke",
                               body: ["token": token.access, "client_id": client.id, "client_secret": client.secret],
                               authorized: false)
        }
        disconnectLocally()
    }

    private func disconnectLocally() {
        token = nil
        username = nil
        lastSync = nil
        Keychain.delete(Self.tokenKey)
        UserDefaults.standard.removeObject(forKey: Self.userKey)
        UserDefaults.standard.removeObject(forKey: Self.syncKey)
    }

    private func store(tokenData data: Data) throws {
        struct Response: Decodable {
            let access_token: String
            let refresh_token: String
            let expires_in: Double
        }
        let response = try JSONDecoder().decode(Response.self, from: data)
        let value = Token(access: response.access_token, refresh: response.refresh_token,
                          expires: .now.addingTimeInterval(response.expires_in))
        token = value
        if let encoded = try? JSONEncoder().encode(value) { _ = Keychain.write(encoded, for: Self.tokenKey) }
    }

    private func refreshToken() async throws {
        guard let client, let token else { throw TraktError.missingClient }
        let (data, status) = try await raw("POST", "/oauth/token", body: [
            "refresh_token": token.refresh, "client_id": client.id, "client_secret": client.secret,
            "redirect_uri": "urn:ietf:wg:oauth:2.0:oob", "grant_type": "refresh_token",
        ], authorized: false)
        guard status == 200 else {
            if status == 400 || status == 401 { disconnectLocally() }
            throw TraktError.status(status)
        }
        try store(tokenData: data)
    }

    private func loadUser() async {
        struct Settings: Decodable {
            struct User: Decodable { let username: String? }
            let user: User?
        }
        guard let data = try? await send("GET", "/users/settings"),
              let name = try? JSONDecoder().decode(Settings.self, from: data).user?.username else { return }
        username = name
        UserDefaults.standard.set(name, forKey: Self.userKey)
    }

    // MARK: HTTP

    private func raw(_ method: String, _ path: String, body: [String: Any]? = nil,
                     authorized: Bool = true) async throws -> (Data, Int) {
        guard let client, let url = URL(string: Self.api + path) else { throw TraktError.missingClient }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 30
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("2", forHTTPHeaderField: "trakt-api-version")
        request.setValue(client.id, forHTTPHeaderField: "trakt-api-key")
        if authorized, let token { request.setValue("Bearer \(token.access)", forHTTPHeaderField: "Authorization") }
        if let body { request.httpBody = try JSONSerialization.data(withJSONObject: body) }
        let (data, response) = try await URLSession.shared.data(for: request)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    /// Požadavek s přihlášením; token se před vypršením i po odmítnutí obnoví.
    private func send(_ method: String, _ path: String, body: [String: Any]? = nil,
                      authorized: Bool = true) async throws -> Data {
        if authorized, let token, token.expires < .now.addingTimeInterval(86_400) {
            try await refreshToken()
        }
        var (data, status) = try await raw(method, path, body: body, authorized: authorized)
        if authorized, status == 401 {
            try await refreshToken()
            (data, status) = try await raw(method, path, body: body, authorized: authorized)
        }
        guard (200..<300).contains(status) else { throw TraktError.status(status) }
        return data
    }

    // MARK: Scrobbling a historie

    enum ScrobbleAction: String { case start, pause, stop }

    func scrobble(_ action: ScrobbleAction, _ context: PlaybackContext, progress: Double) {
        guard isConnected, let target = TraktTarget(context) else { return }
        var body = target.body
        body["progress"] = min(max(progress, 0), 100)
        Task {
            do {
                _ = try await send("POST", "/scrobble/\(action.rawValue)", body: body)
            } catch {
                Self.log.notice("scrobble \(action.rawValue) failed: \(error.localizedDescription)")
            }
        }
    }

    /// Ruční označení zhlédnutého nebo nezhlédnutého.
    func setWatched(_ watched: Bool, _ context: PlaybackContext) {
        guard isConnected, let target = TraktTarget(context) else { return }
        Task {
            _ = try? await send("POST", watched ? "/sync/history" : "/sync/history/remove", body: target.historyBody)
        }
    }

    // MARK: Synchronizace

    private struct IDs: Decodable {
        let imdb: String?
        let tmdb: Int?
    }

    private struct Media: Decodable {
        let title: String?
        let year: Int?
        let ids: IDs
    }

    private struct WatchedMovie: Decodable { let movie: Media }

    private struct WatchedShow: Decodable {
        struct Season: Decodable {
            struct Episode: Decodable { let number: Int }
            let number: Int
            let episodes: [Episode]?
        }
        let show: Media
        let seasons: [Season]?
    }

    private struct PlaybackItem: Decodable {
        struct Episode: Decodable {
            let season: Int
            let number: Int
            let title: String?
        }
        let progress: Double
        let paused_at: String?
        let type: String
        let movie: Media?
        let show: Media?
        let episode: Episode?
    }

    /// Stáhne zhlédnuté a rozkoukané. Bez `force` nejvýš jednou za 10 minut.
    func sync(watch: WatchStore, store: AddonStore, force: Bool = false) async {
        guard isConnected, !syncing else { return }
        if !force, let lastSync, Date.now.timeIntervalSince(lastSync) < 600 { return }
        syncing = true
        defer { syncing = false }
        do {
            let decoder = JSONDecoder()
            let movies = try decoder.decode([WatchedMovie].self, from: try await send("GET", "/sync/watched/movies"))
            let shows = try decoder.decode([WatchedShow].self, from: try await send("GET", "/sync/watched/shows"))
            var keys = Set<String>()
            for movie in movies {
                if let imdb = movie.movie.ids.imdb { keys.insert(TraktTarget(imdb: imdb).key) }
            }
            for show in shows {
                guard let imdb = show.show.ids.imdb else { continue }
                for season in show.seasons ?? [] {
                    for episode in season.episodes ?? [] {
                        keys.insert(TraktTarget(imdb: imdb, season: season.number, episode: episode.number).key)
                    }
                }
            }
            let playback = try decoder.decode([PlaybackItem].self, from: try await send("GET", "/sync/playback?limit=30"))
            var entries: [WatchEntry] = []
            for item in playback.prefix(20) {
                if let entry = await entry(for: item, store: store) { entries.append(entry) }
            }
            watch.setRemote(watched: keys, entries: entries)
            if username == nil { await loadUser() }
            lastSync = .now
            UserDefaults.standard.set(lastSync, forKey: Self.syncKey)
            syncError = nil
        } catch {
            syncError = error.localizedDescription
            Self.log.notice("sync failed: \(error.localizedDescription)")
        }
    }

    /// Rozkoukaný titul z Traktu převede na položku addonu, aby šel rovnou přehrát.
    private func entry(for item: PlaybackItem, store: AddonStore) async -> WatchEntry? {
        let isEpisode = item.type == "episode"
        guard let media = isEpisode ? item.show : item.movie, let imdb = media.ids.imdb,
              let title = media.title else { return nil }
        let type = isEpisode ? "series" : "movie"
        guard let preview = await resolve(imdb: imdb, type: type, title: title, year: media.year, store: store)
        else { return nil }
        let updated = item.paused_at.flatMap { try? Date($0, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)) }
            ?? .now
        var context = PlaybackContext(item: preview, videoID: preview.id, title: preview.name)
        if isEpisode, let episode = item.episode {
            guard let meta = await store.meta(type: type, id: preview.id),
                  let video = meta.videos?.compactMap(\.value).first(where: {
                      $0.season == episode.season && ($0.episode ?? $0.number) == episode.number
                  }) else { return nil }
            let code = String(format: "S%02dE%02d", episode.season, episode.number)
            context = PlaybackContext(item: preview, videoID: video.id,
                                      title: "\(preview.name) · \(code)\(episode.title.map { " \($0)" } ?? "")",
                                      season: episode.season, episode: episode.number)
        }
        // Pozice je v procentech, přehrávač ji po zjištění délky přepočítá.
        return WatchEntry(context: context, position: item.progress, duration: 100, updated: updated)
    }

    /// Najde titul v katalozích addonů podle názvu a ověří ho přes IMDb ID.
    private func resolve(imdb: String, type: String, title: String, year: Int?, store: AddonStore) async -> MetaPreview? {
        let cacheKey = "\(type)|\(imdb)"
        if let hit = resolved[cacheKey] { return hit }
        var found: MetaPreview?
        search: for addon in store.addons {
            for catalog in addon.manifest.catalogs where catalog.type == type && catalog.supportsSearch {
                guard let items = try? await AddonClient.catalog(base: addon.base, type: type, id: catalog.id,
                                                                 search: title) else { continue }
                if let hit = items.first(where: { TMDBClient.imdbID(in: $0.id) == imdb }) {
                    found = hit
                    break search
                }
            }
        }
        if found == nil, store.addons.contains(where: { $0.manifest.handles("meta", type: type, id: imdb) }) {
            found = MetaPreview(id: imdb, type: type, name: title, poster: nil,
                                releaseInfo: year.map(String.init))
        }
        if let found {
            resolved[cacheKey] = found
            UserDefaults.standard.set(try? JSONEncoder().encode(resolved), forKey: Self.resolvedKey)
        }
        return found
    }
}
