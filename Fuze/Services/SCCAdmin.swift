import Foundation
import Observation

/// Účet Stream Cinema a správa databáze přes admin API v scc-api (`/admin/api/…`, dřív scc-core-api).
/// Stejné přihlášení jako v iOS-SCC: JWT (access + refresh s rotací) v Keychainu, role
/// viewer < editor < admin. Bez přihlášení appka správu nikde neukazuje.
@MainActor
@Observable
final class SCCAccount {
    static let shared = SCCAccount()

    enum Role: String, Codable, Comparable {
        case viewer, editor, admin
        private var level: Int { switch self { case .viewer: 0; case .editor: 1; case .admin: 2 } }
        static func < (a: Role, b: Role) -> Bool { a.level < b.level }
        var title: String { switch self { case .viewer: "Divák"; case .editor: "Editor"; case .admin: "Admin" } }
    }

    struct User: Codable, Equatable {
        let id: String
        let username: String
        let role: Role
    }

    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private(set) var user: User?
    var isSignedIn: Bool { user != nil }
    func can(_ role: Role) -> Bool { (user?.role).map { $0 >= role } ?? false }

    private static let userKey = "sccAdminUser"
    private static let accessKey = "sccAdminAccess"
    private static let refreshKey = "sccAdminRefresh"

    /// Adresa scc-api: vždy server nainstalovaného doplňku Stream Cinema.
    var server: String? { Self.serverFromAddons(AddonStore.loadURLs()) }

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.userKey),
           Keychain.read(Self.accessKey) != nil {
            user = try? JSONDecoder().decode(User.self, from: data)
        }
    }

    /// Server z nainstalovaného doplňku (`…/stremio/<klíč>/manifest.json`).
    static func serverFromAddons(_ urls: [String]) -> String? {
        for url in urls {
            guard url.contains("/stremio/"), let components = URLComponents(string: url),
                  let scheme = components.scheme, let host = components.host else { continue }
            return "\(scheme)://\(host)" + (components.port.map { ":\($0)" } ?? "")
        }
        return nil
    }

    private var baseURL: URL? {
        server.flatMap(URL.init(string:))
    }

    // MARK: Přihlášení

    func signIn(username: String, password: String, register: Bool) async throws {
        let json = try await send(register ? "/admin/api/auth/register" : "/admin/api/auth/login",
                                  method: "POST", body: ["username": username, "password": password], auth: false)
        try store(session: json)
    }

    func signOut() async {
        if let refresh = token(Self.refreshKey) {
            _ = try? await send("/admin/api/auth/logout", method: "POST", body: ["refreshToken": refresh], auth: false)
        }
        clear()
    }

    /// Obnoví roli ze serveru (mohla se změnit).
    func refreshUser() async {
        guard isSignedIn, let json = try? await send("/admin/api/auth/me"),
              let data = try? JSONSerialization.data(withJSONObject: json["user"] ?? [:]),
              let fresh = try? JSONDecoder().decode(User.self, from: data) else { return }
        user = fresh
        UserDefaults.standard.set(data, forKey: Self.userKey)
    }

    private func store(session json: [String: Any]) throws {
        guard let access = json["accessToken"] as? String, let refresh = json["refreshToken"] as? String,
              let userJSON = json["user"], let data = try? JSONSerialization.data(withJSONObject: userJSON),
              let user = try? JSONDecoder().decode(User.self, from: data) else {
            throw Failure(message: "Server vrátil neočekávanou odpověď.")
        }
        _ = Keychain.write(Data(access.utf8), for: Self.accessKey)
        _ = Keychain.write(Data(refresh.utf8), for: Self.refreshKey)
        UserDefaults.standard.set(data, forKey: Self.userKey)
        self.user = user
    }

    private func clear() {
        Keychain.delete(Self.accessKey)
        Keychain.delete(Self.refreshKey)
        UserDefaults.standard.removeObject(forKey: Self.userKey)
        user = nil
    }

    private func token(_ key: String) -> String? {
        Keychain.read(key).map { String(decoding: $0, as: UTF8.self) }
    }

    // MARK: Požadavky

    private func request(_ path: String, method: String, body: [String: Any]?, auth: Bool,
                         accept: String = "application/json") throws -> URLRequest {
        guard let base = baseURL, let url = URL(string: base.absoluteString + path) else {
            throw Failure(message: "Nejdřív nainstaluj doplněk Stream Cinema (Nastavení → Doplňky).")
        }
        var request = URLRequest(url: url, timeoutInterval: 60)
        request.httpMethod = method
        request.setValue(accept, forHTTPHeaderField: "Accept")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        if auth, let access = token(Self.accessKey) {
            request.setValue("Bearer \(access)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    /// JSON požadavek; při 401 jednou obnoví token (refresh s rotací) a zopakuje.
    @discardableResult
    func send(_ path: String, method: String = "GET", body: [String: Any]? = nil,
              auth: Bool = true) async throws -> [String: Any] {
        try await sendAny(path, method: method, body: body, auth: auth) as? [String: Any] ?? [:]
    }

    /// Jako `send`, ale vrací i pole (některé admin endpointy vrací JSON pole).
    func sendAny(_ path: String, method: String = "GET", body: [String: Any]? = nil,
                 auth: Bool = true) async throws -> Any {
        var (data, status) = try await perform(try request(path, method: method, body: body, auth: auth))
        if status == 401, auth, await renew() {
            (data, status) = try await perform(try request(path, method: method, body: body, auth: auth))
        }
        let parsed = try? JSONSerialization.jsonObject(with: data)
        guard (200..<300).contains(status) else {
            if status == 401, auth { clear() }
            let json = parsed as? [String: Any] ?? [:]
            throw Failure(message: (json["error"] as? String) ?? (json["message"] as? String)
                          ?? "Server odpověděl chybou \(status).")
        }
        return parsed ?? [String: Any]()
    }

    private func perform(_ request: URLRequest) async throws -> (Data, Int) {
        let (data, response) = try await URLSession.shared.data(for: request)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    private var renewing: Task<Bool, Never>?

    /// Nový access token z refresh tokenu; souběžné požadavky čekají na jedno obnovení.
    private func renew() async -> Bool {
        if let renewing { return await renewing.value }
        let task = Task { () -> Bool in
            guard let refresh = token(Self.refreshKey),
                  let json = try? await send("/admin/api/auth/refresh", method: "POST",
                                             body: ["refreshToken": refresh], auth: false) else { return false }
            return (try? store(session: json)) != nil
        }
        renewing = task
        let result = await task.value
        renewing = nil
        return result
    }

    // MARK: Databáze

    /// ID záznamu v databázi pro titul z TMDB / IMDb, nebo nil, když tam není.
    func findMedia(tmdbID: Int?, imdbID: String?, series: Bool) async throws -> String? {
        let type = series ? "tvshow" : "movie"
        var queries: [(param: String, service: String, value: String)] = []
        if let tmdbID { queries.append(("tmdb_id", "tmdb", String(tmdbID))) }
        if let imdbID, imdbID.hasPrefix("tt") { queries.append(("imdb_id", "imdb", imdbID)) }
        for query in queries {
            let json = try await send("/admin/api/media?\(query.param)=\(query.value)&type=\(type)&limit=1&sort=added")
            // Starší server filtr imdb_id nezná a vrátil by libovolný titul – proto kontrola shody.
            guard let doc = (json["docs"] as? [[String: Any]])?.first,
                  let services = doc["services"] as? [String: Any],
                  "\(services[query.service] ?? "")" == query.value,
                  let id = Self.objectID(doc["_id"]) else { continue }
            return id
        }
        return nil
    }

    nonisolated private static func objectID(_ value: Any?) -> String? {
        if let string = value as? String { return string }
        if let dict = value as? [String: Any] { return dict["$oid"] as? String }
        return nil
    }

    /// Událost ze serveru (SSE `data: {step, msg, …}`).
    struct ImportEvent {
        let step: String
        let message: String?
        let id: String?
        let title: String?
        let raw: [String: Any]
    }

    /// Dlouhá úloha se SSE průběhem. Poslední událost má `step == "done"` nebo `"error"`.
    /// Server úlohu dokončí i po odpojení (import, test streamů).
    func events(_ path: String, body: [String: Any]) -> AsyncThrowingStream<ImportEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    @MainActor func open() async throws -> (URLSession.AsyncBytes, Int) {
                        var request = try request(path, method: "POST", body: body, auth: true,
                                                  accept: "text/event-stream")
                        request.timeoutInterval = 900
                        let (bytes, response) = try await URLSession.shared.bytes(for: request)
                        return (bytes, (response as? HTTPURLResponse)?.statusCode ?? 0)
                    }
                    var (bytes, status) = try await open()
                    if status == 401, await renew() { (bytes, status) = try await open() }
                    guard (200..<300).contains(status) else {
                        var data = Data()
                        for try await byte in bytes { data.append(byte) }
                        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                        throw Failure(message: status == 403 ? "Na tohle potřebuješ roli Editor."
                                      : (json?["error"] as? String) ?? "Server odpověděl chybou \(status).")
                    }
                    for try await line in bytes.lines {
                        guard line.hasPrefix("data:") else { continue }
                        let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                        guard let json = (try? JSONSerialization.jsonObject(with: Data(payload.utf8))) as? [String: Any]
                        else { continue }
                        let event = ImportEvent(step: json["step"] as? String ?? "",
                                                message: json["msg"] as? String ?? json["message"] as? String,
                                                id: Self.objectID(json["id"]), title: json["title"] as? String, raw: json)
                        continuation.yield(event)
                        if event.step == "done" || event.step == "error" { break }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Import z TMDB s průběhem.
    func importFromTMDB(tmdbID: Int, series: Bool) -> AsyncThrowingStream<ImportEvent, Error> {
        events("/admin/api/tmdb/import", body: ["tmdb_id": tmdbID, "type": series ? "tv" : "movie"])
    }

    // MARK: Streamy

    /// Klíč z adresy doplňku Stream Cinema (`…/stremio/<klíč>/manifest.json`), nese přihlášení k Webshare.
    static func addonKey(_ urls: [String]) -> String? {
        for url in urls {
            guard let range = url.range(of: "/stremio/") else { continue }
            let key = url[range.upperBound...].prefix { $0 != "/" }
            if !key.isEmpty { return String(key) }
        }
        return nil
    }

    enum Provider: String, CaseIterable, Identifiable {
        case webshare, fastshare, hellspy
        var id: String { rawValue }
        var title: String { switch self { case .webshare: "Webshare"; case .fastshare: "Fastshare"; case .hellspy: "Hellspy" } }
    }

    /// Výsledek hledání souboru u poskytovatele.
    struct FileResult: Identifiable, Hashable {
        let id: String              // ident
        let name: String
        let size: Int64?
        let downloadURL: String?
        let match: Double?          // shoda názvu 0–1 (jen chytré hledání)
        let strong: Bool
        let language: String?
        let votes: (up: Int, down: Int)
        let locked: Bool

        static func == (a: FileResult, b: FileResult) -> Bool { a.id == b.id }
        func hash(into hasher: inout Hasher) { hasher.combine(id) }

        init?(_ json: [String: Any]) {
            guard let ident = json["ident"] as? String, !ident.isEmpty else { return nil }
            id = ident
            name = json["name"] as? String ?? json["filename"] as? String ?? ident
            size = (json["size"] as? NSNumber)?.int64Value ?? Int64(json["size"] as? String ?? "")
            downloadURL = json["download_url"] as? String
            match = (json["match"] as? NSNumber)?.doubleValue
            strong = json["strongMatch"] as? Bool ?? false
            language = (json["language"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            votes = ((json["posVotes"] as? NSNumber)?.intValue ?? 0, (json["negVotes"] as? NSNumber)?.intValue ?? 0)
            locked = json["protected"] as? Bool ?? false
        }

        /// Pro analýzu na serveru (Fastshare a Hellspy potřebují i download_url).
        var payload: [String: Any] {
            var dict: [String: Any] = ["ident": id, "name": name]
            if let size { dict["size"] = size }
            if let downloadURL { dict["download_url"] = downloadURL }
            return dict
        }
    }

    /// Server hledá pod účtem z doplňku (bez hesla); přihlásí se jen když je potřeba. Hellspy účet nepotřebuje.
    func prepare(_ provider: Provider) async throws {
        let status = try await send("/admin/api/\(provider.rawValue)/status")
        if status["ready"] as? Bool == true || provider == .hellspy { return }
        guard let key = Self.addonKey(AddonStore.loadURLs()) else {
            throw Failure(message: "Doplněk Stream Cinema nemá přihlášení k \(provider.title).")
        }
        do {
            try await send("/admin/api/\(provider.rawValue)/login-addon", method: "POST", body: ["key": key])
        } catch let error as Failure where error.message.contains("Neznámá API routa") {
            throw Failure(message: "Server ještě neumí přihlášení k \(provider.title) z doplňku – chybí aktualizace scc-api.")
        }
    }

    /// Chytré hledání podle titulu v databázi (dotazy z názvů a roku, seřazeno podle shody).
    func smartSearch(_ provider: Provider, mediaID: String) async throws -> (results: [FileResult], queries: [String]) {
        let json = try await send("/admin/api/\(provider.rawValue)/smart-search-media", method: "POST",
                                  body: ["media_id": mediaID])
        let results = (json["results"] as? [[String: Any]] ?? []).compactMap(FileResult.init)
        return (results, json["queries"] as? [String] ?? [])
    }

    /// Ruční hledání vlastního dotazu.
    func search(_ provider: Provider, query: String) async throws -> [FileResult] {
        let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? query
        let param = provider == .webshare ? "q" : "term"
        let json = try await sendAny("/admin/api/\(provider.rawValue)/search?\(param)=\(encoded)")
        let list = json as? [[String: Any]] ?? (json as? [String: Any])?["results"] as? [[String: Any]] ?? []
        return list.compactMap(FileResult.init)
    }

    /// Identy streamů, které už u média jsou.
    func savedIdents(_ provider: Provider, mediaID: String) async -> Set<String> {
        let json = try? await sendAny("/admin/api/\(provider.rawValue)/saved-idents?media_id=\(mediaID)")
        return Set((json as? [Any] ?? []).compactMap { $0 as? String })
    }

    /// Analýza vybraných souborů (MediaInfo na serveru). Nic neukládá; výsledek se uloží přes `commit`.
    func analyze(_ provider: Provider, mediaID: String, files: [FileResult]) -> AsyncThrowingStream<ImportEvent, Error> {
        events("/admin/api/\(provider.rawValue)/analyze-selected",
               body: ["media_id": mediaID, "files": files.map(\.payload)])
    }

    /// Uloží vybrané streamy z analýzy.
    func commit(_ provider: Provider, runID: String, idents: [String]) async throws -> Int {
        let json = try await send("/admin/api/\(provider.rawValue)/auto-add/commit", method: "POST",
                                  body: ["run_id": runID, "idents": idents])
        return json["added"] as? Int ?? idents.count
    }

    /// Analýza začátku souboru staženého v telefonu (MediaInfo na serveru). Server sám
    /// soubor nestahuje – u Hellspy jeho sdílená IP narážela na limit (HTTP 429).
    func analyzeHead(of file: FileResult) async throws -> [String: Any] {
        guard let link = file.downloadURL, let url = URL(string: link) else {
            throw Failure(message: "Soubor nemá odkaz ke stažení.")
        }
        var download = URLRequest(url: url, timeoutInterval: 60)
        download.setValue("bytes=0-\(6 * 1024 * 1024 - 1)", forHTTPHeaderField: "Range")
        let (head, response) = try await URLSession.shared.data(for: download)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 429 { throw Failure(message: "Hellspy omezuje stahování (HTTP 429), zkus to za pár minut.") }
        guard (200..<300).contains(status), !head.isEmpty else {
            throw Failure(message: "Soubor nejde stáhnout (HTTP \(status)).")
        }
        let limited = head.prefix(8 * 1024 * 1024 - 1)

        func post() throws -> URLRequest {
            var request = try request("/admin/api/analysis/mediainfo-blob", method: "POST", body: nil, auth: true)
            request.timeoutInterval = 120
            request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            request.httpBody = Data(limited)
            return request
        }
        var (data, code) = try await perform(try post())
        if code == 401, await renew() { (data, code) = try await perform(try post()) }
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard (200..<300).contains(code) else {
            throw Failure(message: json["error"] as? String ?? "Analýza selhala (\(code)).")
        }
        return json
    }

    /// Uloží jeden stream s výsledkem analýzy (`/admin/api/<zdroj>/add-stream`).
    func addStream(_ provider: Provider, mediaID: String, file: FileResult, fileInfo: [String: Any]) async throws {
        var body = file.payload
        body["media_id"] = mediaID
        body["fileInfo"] = fileInfo.filter { $0.key != "debug" && $0.key != "ok" }
        try await send("/admin/api/\(provider.rawValue)/add-stream", method: "POST", body: body)
    }

    /// Řady seriálu, nebo díly řady (`/admin/api/media/{id}/children`).
    func children(of mediaID: String) async throws -> [Child] {
        guard let base = baseURL, let url = URL(string: base.absoluteString + "/admin/api/media/\(mediaID)/children"),
              let access = token(Self.accessKey) else { throw Failure(message: "Nejsi přihlášený.") }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(access)", forHTTPHeaderField: "Authorization")
        var (data, status) = try await perform(request)
        if status == 401, await renew(), let fresh = token(Self.accessKey) {
            request.setValue("Bearer \(fresh)", forHTTPHeaderField: "Authorization")
            (data, status) = try await perform(request)
        }
        guard (200..<300).contains(status),
              let list = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else {
            throw Failure(message: "Nepodařilo se načíst díly (\(status)).")
        }
        return list.compactMap(Child.init)
    }

    struct Child: Identifiable, Hashable {
        let id: String
        let season: Int?
        let episode: Int?
        let title: String?
        let streams: Int

        init?(_ json: [String: Any]) {
            guard let id = SCCAccount.objectID(json["_id"]) else { return nil }
            self.id = id
            let labels = json["info_labels"] as? [String: Any] ?? [:]
            season = labels["season"] as? Int
            episode = labels["episode"] as? Int
            let i18n = json["i18n_info_labels"] as? [[String: Any]] ?? []
            title = (i18n.first { $0["lang"] as? String == "cs" } ?? i18n.first)?["title"] as? String
                ?? labels["title"] as? String
            streams = json["available_streams"].flatMap { ($0 as? [String: Any])?["count"] as? Int } ?? 0
        }
    }
}
