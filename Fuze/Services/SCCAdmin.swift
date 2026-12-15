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
        var code: Int = 0
        var errorDescription: String? { message }
    }

    private(set) var user: User?
    var isSignedIn: Bool { user != nil }
    func can(_ role: Role) -> Bool { (user?.role).map { $0 >= role } ?? false }

    private static let userKey = "sccAdminUser"
    private static let accessKey = "sccAdminAccess"
    private static let refreshKey = "sccAdminRefresh"
    /// Server, na který se uživatel přihlásil. Heslo, JWT i klíč doplňku jdou jen sem –
    /// pozdější instalace jiného doplňku přihlášení nikam nepřesměruje.
    private static let serverKey = "sccAdminServer"

    /// ID manifestu doplňku Stream Cinema (scc-api `api/stremio.py`).
    static let manifestID = "cz.streamcinema.addon"

    /// Adresa scc-api: po přihlášení pevně ta, kam se uživatel přihlásil,
    /// jinak server nainstalovaného doplňku Stream Cinema.
    var server: String? {
        if isSignedIn, let pinned = UserDefaults.standard.string(forKey: Self.serverKey) { return pinned }
        return Self.serverFromAddons(AddonStore.loadURLs())
    }

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.userKey),
           Keychain.read(Self.accessKey) != nil {
            user = try? JSONDecoder().decode(User.self, from: data)
        }
        // Přihlášení ze starší verze (bez uloženého serveru): připnout současný.
        if user != nil, UserDefaults.standard.string(forKey: Self.serverKey) == nil,
           let current = Self.serverFromAddons(AddonStore.loadURLs()) {
            UserDefaults.standard.set(current, forKey: Self.serverKey)
        }
    }

    /// Adresa nainstalovaného doplňku Stream Cinema. Bere se jen doplněk s manifestem
    /// Stream Cinema a přes https (http jen na místní síti) – cizí doplněk s `/stremio/`
    /// v adrese tak nedostane heslo ani klíč s přihlášením k Webshare.
    static func sccAddonURL(_ urls: [String]) -> String? {
        urls.first { url in
            guard url.contains("/stremio/"), let components = URLComponents(string: url),
                  let scheme = components.scheme?.lowercased(), let host = components.host,
                  scheme == "https" || (scheme == "http" && isLocalHost(host)) else { return false }
            return AddonStore.cachedManifest(url)?.id == manifestID
        }
    }

    /// Server z nainstalovaného doplňku (`…/stremio/<klíč>/manifest.json`).
    static func serverFromAddons(_ urls: [String]) -> String? {
        guard let url = sccAddonURL(urls), let components = URLComponents(string: url),
              let scheme = components.scheme, let host = components.host else { return nil }
        return "\(scheme)://\(host)" + (components.port.map { ":\($0)" } ?? "")
    }

    /// Stejný původ (schéma, host, port)?
    static func sameOrigin(_ a: String, _ b: String) -> Bool {
        guard let x = URLComponents(string: a), let y = URLComponents(string: b) else { return false }
        return x.scheme?.lowercased() == y.scheme?.lowercased()
            && x.host?.lowercased() == y.host?.lowercased()
            && (x.port ?? -1) == (y.port ?? -1)
    }

    /// localhost, .local nebo privátní IPv4 (vývoj na místní síti).
    static func isLocalHost(_ host: String) -> Bool {
        let h = host.lowercased()
        if h == "localhost" || h.hasSuffix(".local") { return true }
        let parts = h.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return false }
        return parts[0] == 10 || parts[0] == 127 || (parts[0] == 192 && parts[1] == 168)
            || (parts[0] == 172 && (16...31).contains(parts[1]))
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
        if let server = baseURL?.absoluteString, UserDefaults.standard.string(forKey: Self.serverKey) == nil {
            UserDefaults.standard.set(server, forKey: Self.serverKey)
        }
        self.user = user
    }

    private func clear() {
        Keychain.delete(Self.accessKey)
        Keychain.delete(Self.refreshKey)
        UserDefaults.standard.removeObject(forKey: Self.userKey)
        UserDefaults.standard.removeObject(forKey: Self.serverKey)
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
        if status == 401, auth {
            switch await renew() {
            case .renewed: (data, status) = try await perform(try request(path, method: method, body: body, auth: auth))
            case .rejected: break
            case .unreachable: throw Failure(message: "Server Stream Cinema neodpovídá, zkus to za chvíli.")
            }
        }
        let parsed = try? JSONSerialization.jsonObject(with: data)
        guard (200..<300).contains(status) else {
            // Odhlásit jen když server odmítl i obnovení (ne při výpadku spojení).
            if status == 401, auth, token(Self.accessKey) != nil, lastRenewRejected { clear() }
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

    enum Renewal { case renewed, rejected, unreachable }
    private var renewing: Task<Renewal, Never>?
    private var lastRenewRejected = false

    /// Nový access token z refresh tokenu; souběžné požadavky čekají na jedno obnovení.
    /// `rejected` jen když server refresh token odmítl – výpadek spojení neodhlašuje.
    private func renew() async -> Renewal {
        if let renewing { return await renewing.value }
        let task = Task { () -> Renewal in
            guard let refresh = token(Self.refreshKey) else { return .rejected }
            guard let base = baseURL, let url = URL(string: base.absoluteString + "/admin/api/auth/refresh") else {
                return .unreachable
            }
            var request = URLRequest(url: url, timeoutInterval: 90)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try? JSONSerialization.data(withJSONObject: ["refreshToken": refresh])
            guard let (data, status) = try? await perform(request) else { return .unreachable }
            if status == 401 || status == 400 { return .rejected }
            guard (200..<300).contains(status),
                  let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  (try? store(session: json)) != nil else { return .unreachable }
            return .renewed
        }
        renewing = task
        let result = await task.value
        renewing = nil
        lastRenewRejected = result == .rejected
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
                    if status == 401, await renew() == .renewed { (bytes, status) = try await open() }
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
    /// Jen z doplňku Stream Cinema (viz `sccAddonURL`) a jen když vede na server,
    /// kam je uživatel přihlášený (`server`) – klíč nese přihlášení k Webshare.
    static func addonKey(_ urls: [String], server: String? = nil) -> String? {
        guard let url = sccAddonURL(urls), let range = url.range(of: "/stremio/") else { return nil }
        if let server, !sameOrigin(url, server) { return nil }
        let key = url[range.upperBound...].prefix { $0 != "/" }
        return key.isEmpty ? nil : String(key)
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
        guard let key = Self.addonKey(AddonStore.loadURLs(), server: server) else {
            throw Failure(message: "Doplněk Stream Cinema nemá přihlášení k \(provider.title).")
        }
        do {
            try await send("/admin/api/\(provider.rawValue)/login-addon", method: "POST", body: ["key": key])
        } catch let error as Failure where error.message.contains("Neznámá API routa") {
            throw Failure(message: "Server ještě neumí přihlášení k \(provider.title) z doplňku – chybí aktualizace scc-api.")
        }
    }

    /// Přihlášení serveru k poskytovateli jménem a heslem (když přihlášení z doplňku propadlo).
    /// Heslo jde jen na vlastní server, ten se přihlásí a drží jen relaci.
    func login(_ provider: Provider, username: String, password: String) async throws {
        try await send("/admin/api/\(provider.rawValue)/login", method: "POST",
                       body: ["username": username, "password": password])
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
    /// Stahuje se nejdřív 2 MB (stačí na hlavičku MKV), až když nestačí, 6 MB; stahování
    /// se utne i tehdy, když CDN ignoruje Range a posílá celý soubor.
    func analyzeHead(of file: FileResult) async throws -> [String: Any] {
        guard let link = file.downloadURL, let url = URL(string: link) else {
            throw Failure(message: "Soubor nemá odkaz ke stažení.")
        }
        var lastError: Error = Failure(message: "Analýza selhala.")
        for limit in [2 * 1024 * 1024, 6 * 1024 * 1024] {
            let head = try await HeadDownload.fetch(url, limit: limit)
            do {
                return try await mediaInfo(head)
            } catch let error as Failure where error.code == 422 {
                lastError = error   // málo dat → zkusit víc
            }
        }
        throw lastError
    }

    private func mediaInfo(_ head: Data) async throws -> [String: Any] {
        func post() throws -> URLRequest {
            var request = try request("/admin/api/analysis/mediainfo-blob", method: "POST", body: nil, auth: true)
            request.timeoutInterval = 120
            request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            request.httpBody = head
            return request
        }
        var (data, code) = try await perform(try post())
        if code == 401, await renew() == .renewed { (data, code) = try await perform(try post()) }
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard (200..<300).contains(code) else {
            throw Failure(message: json["error"] as? String ?? "Analýza selhala (\(code)).", code: code)
        }
        return json
    }

    /// Skóre jako u serverové analýzy (`compute_analysis_score` v scc-api).
    static func analysisScore(_ info: [String: Any]) -> Int {
        func int(_ value: Any?) -> Int? { (value as? NSNumber)?.intValue ?? Int("\(value ?? "")".prefix { $0.isNumber }) }
        var score = 0
        let video = info["video"] as? [String: Any] ?? [:]
        if let width = int(video["width"]) {
            score += width >= 3400 ? 3 : width >= 1800 ? 2 : width >= 1200 ? 1 : 0
        }
        let codec = ("\(video["format"] ?? video["codec"] ?? "")").uppercased()
        if codec.contains("AV1") { score += 3 }
        else if codec.contains("HEVC") || codec.contains("265") || codec.contains("VP9") { score += 2 }
        else if codec.contains("AVC") || codec.contains("264") { score += 1 }
        let hdr = "\(video["hdr"] ?? "")"
        if !hdr.isEmpty, hdr != "0", hdr.lowercased() != "false", hdr != "<null>" { score += 1 }
        let audio = info["audio"] as? [[String: Any]] ?? []
        func language(_ track: [String: Any]) -> String { ("\(track["language"] ?? "")").lowercased() }
        let czech = audio.filter { ["cs", "cz", "cze", "ces"].contains(language($0)) }
        if !czech.isEmpty {
            let best = czech.map { int($0["channels"]) ?? 2 }.max() ?? 2
            score += min(4, max(1, best / 2))
        } else if audio.contains(where: { ["sk", "slo", "slk"].contains(language($0)) }) {
            score += 1
        }
        let subtitles = info["subtitles"] as? [[String: Any]] ?? []
        if subtitles.contains(where: { ["cs", "cz", "cze", "ces"].contains(language($0)) }) { score += 1 }
        return score
    }

    /// Uloží jeden stream s výsledkem analýzy (`/admin/api/<zdroj>/add-stream`).
    func addStream(_ provider: Provider, mediaID: String, file: FileResult, fileInfo: [String: Any]) async throws {
        var body = file.payload
        body["media_id"] = mediaID
        body["fileInfo"] = fileInfo.filter { $0.key != "debug" && $0.key != "ok" }
        try await send("/admin/api/\(provider.rawValue)/add-stream", method: "POST", body: body)
    }

    /// Uložený stream z databáze (`/admin/api/streams`).
    struct SavedStream: Identifiable {
        let id: String
        var name: String
        let size: Int64?
        let provider: String
        var validated: Bool
        let width: Int?
        let height: Int?
        let codec: String?
        let hdr: String?
        let audio: [(language: String?, codec: String?, channels: String?)]
        let subtitles: [String?]
        let score: Int?
        let duration: Double?

        init?(_ json: [String: Any]) {
            guard let id = SCCAccount.objectID(json["_id"]) else { return nil }
            func int(_ value: Any?) -> Int? { (value as? NSNumber)?.intValue ?? (value as? String).flatMap { Int($0) } }
            self.id = id
            name = json["name"] as? String ?? "Bez názvu"
            size = (json["size"] as? NSNumber)?.int64Value
            provider = json["provider"] as? String ?? "webshare"
            validated = json["validated"] as? Bool ?? true
            let video = (json["video"] as? [[String: Any]])?.first ?? [:]
            width = int(video["width"])
            height = int(video["height"])
            codec = video["codec"] as? String
            hdr = video["hdr"].flatMap { $0 is NSNull ? nil : "\($0)" }
            audio = (json["audio"] as? [[String: Any]] ?? []).map {
                ($0["language"] as? String, $0["codec"] as? String, $0["channels"].flatMap { $0 is NSNull ? nil : "\($0)" })
            }
            subtitles = (json["subtitles"] as? [[String: Any]] ?? []).map { $0["language"] as? String }
            score = int(json["auto_score"])
            duration = (video["duration"] as? NSNumber)?.doubleValue
        }
    }

    func streams(mediaID: String) async throws -> [SavedStream] {
        let json = try await send("/admin/api/streams?media_id=\(mediaID)&limit=200")
        return (json["docs"] as? [[String: Any]] ?? []).compactMap(SavedStream.init)
    }

    func updateStream(_ id: String, fields: [String: Any]) async throws {
        try await send("/admin/api/streams/\(id)", method: "PATCH", body: fields)
    }

    func deleteStream(_ id: String) async throws {
        try await send("/admin/api/streams/\(id)", method: "DELETE")
    }

    // MARK: Údaje titulu a údržba

    func media(_ id: String) async throws -> [String: Any] {
        try await send("/admin/api/media/\(id)")
    }

    /// Řada a číslo dílu (nil = titul není díl). Pro doplnění dalších dílů řady.
    func episodeContext(_ id: String) async throws -> (seasonID: String, season: Int?, episode: Int?)? {
        let json = try await media(id)
        let doc = json["media"] as? [String: Any] ?? json
        let labels = doc["info_labels"] as? [String: Any] ?? [:]
        guard labels["mediatype"] as? String == "episode", let parent = Self.objectID(doc["parent_id"]) else { return nil }
        return (parent, labels["season"] as? Int, labels["episode"] as? Int)
    }

    /// Úprava libovolných polí (kromě chráněných) – `PATCH /admin/api/media/{id}/full`.
    func updateMedia(_ id: String, set: [String: Any], unset: [String] = []) async throws {
        var body: [String: Any] = ["set": set]
        if !unset.isEmpty { body["unset"] = unset }
        try await send("/admin/api/media/\(id)/full", method: "PATCH", body: body)
    }

    /// Smaže titul i s řadami, díly a streamy (jen admin).
    func deleteMedia(_ id: String) async throws -> (media: Int, streams: Int) {
        let json = try await send("/admin/api/media/\(id)", method: "DELETE")
        return (json["deleted"] as? Int ?? 0, json["deleted_streams"] as? Int ?? 0)
    }

    func stats() async throws -> [String: Int] {
        let json = try await send("/admin/api/stats")
        return json.compactMapValues { $0 as? Int }
    }

    /// Přepočet agregátů streamů (dostupné kvality, jazyky…) – celá databáze, nebo jeden titul.
    func recalc(_ mediaID: String? = nil) async throws {
        try await send("/admin/api/recalc" + (mediaID.map { "/\($0)" } ?? ""), method: "POST")
    }

    /// Kontrola, zda soubory streamů u poskytovatele pořád existují. Chybějící se označí
    /// jako nefunkční (nemažou se).
    func checkStreams(_ provider: Provider, mediaID: String?) -> AsyncThrowingStream<ImportEvent, Error> {
        var body: [String: Any] = ["delete_missing": false]
        if let mediaID { body["media_id"] = mediaID }
        return events("/admin/api/\(provider.rawValue)/check-streams", body: body)
    }

    /// Řady seriálu, nebo díly řady (`/admin/api/media/{id}/children`).
    func children(of mediaID: String) async throws -> [Child] {
        guard let base = baseURL, let url = URL(string: base.absoluteString + "/admin/api/media/\(mediaID)/children"),
              let access = token(Self.accessKey) else { throw Failure(message: "Nejsi přihlášený.") }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(access)", forHTTPHeaderField: "Authorization")
        var (data, status) = try await perform(request)
        if status == 401, await renew() == .renewed, let fresh = token(Self.accessKey) {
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
        /// Plakát (řada) nebo náhled dílu – z překladů, čeština první.
        let poster: URL?
        let thumb: URL?
        let count: Int?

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
            let ordered = i18n.sorted { a, b in
                let rank: (String?) -> Int = { $0 == "cs" ? 0 : $0 == "en" ? 1 : 2 }
                return rank(a["lang"] as? String) < rank(b["lang"] as? String)
            }
            func art(_ keys: [String]) -> URL? {
                for key in keys {
                    for entry in ordered {
                        if let string = (entry["art"] as? [String: Any])?[key] as? String, !string.isEmpty,
                           let url = URL(string: string) { return url }
                    }
                }
                return nil
            }
            poster = art(["poster", "thumb"])
            thumb = art(["thumb", "fanart", "landscape", "poster"])
            count = (json["children_count"] as? Int) ?? (labels["episode_count"] as? Int)
        }
    }
}

/// Stažení začátku souboru s pevným limitem: po limitu se přenos zruší,
/// i když server ignoruje Range a posílá celý soubor.
private final class HeadDownload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let limit: Int
    private var buffer = Data()
    private var status = 0
    private var continuation: CheckedContinuation<Data, Error>?
    private let lock = NSLock()

    private init(limit: Int) { self.limit = limit }

    static func fetch(_ url: URL, limit: Int) async throws -> Data {
        let download = HeadDownload(limit: limit)
        let session = URLSession(configuration: .ephemeral, delegate: download, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: url, timeoutInterval: 60)
        request.setValue("bytes=0-\(limit - 1)", forHTTPHeaderField: "Range")
        let task = session.dataTask(with: request)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                download.continuation = continuation
                task.resume()
            }
        } onCancel: { task.cancel() }
    }

    private func finish(_ result: Result<Data, Error>) {
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(with: result)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 429 {
            finish(.failure(SCCAccount.Failure(message: "Poskytovatel omezuje stahování (HTTP 429), zkus to za pár minut.")))
            completionHandler(.cancel)
        } else if !(200..<300).contains(status) {
            finish(.failure(SCCAccount.Failure(message: "Soubor nejde stáhnout (HTTP \(status)).")))
            completionHandler(.cancel)
        } else {
            completionHandler(.allow)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        buffer.append(data)
        if buffer.count >= limit {
            dataTask.cancel()
            finish(.success(buffer.prefix(limit)))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error, buffer.isEmpty {
            finish(.failure(error))
        } else {
            finish(.success(buffer.prefix(limit)))
        }
    }
}
