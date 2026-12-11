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

    private static let serverKey = "sccAdminServer"
    private static let userKey = "sccAdminUser"
    private static let accessKey = "sccAdminAccess"
    private static let refreshKey = "sccAdminRefresh"

    /// Adresa scc-api; výchozí je server doplňku Stream Cinema, pokud je nainstalovaný.
    var server: String {
        didSet { UserDefaults.standard.set(server, forKey: Self.serverKey) }
    }

    private init() {
        server = UserDefaults.standard.string(forKey: Self.serverKey) ?? ""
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
        URL(string: server.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "/")))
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
            throw Failure(message: "Chybí adresa serveru Stream Cinema (Nastavení → Stream Cinema).")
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
        var (data, status) = try await perform(try request(path, method: method, body: body, auth: auth))
        if status == 401, auth, await renew() {
            (data, status) = try await perform(try request(path, method: method, body: body, auth: auth))
        }
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard (200..<300).contains(status) else {
            if status == 401, auth { clear() }
            throw Failure(message: (json["error"] as? String) ?? (json["message"] as? String)
                          ?? "Server odpověděl chybou \(status).")
        }
        return json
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

    private static func objectID(_ value: Any?) -> String? {
        if let string = value as? String { return string }
        if let dict = value as? [String: Any] { return dict["$oid"] as? String }
        return nil
    }

    /// Událost importu ze serveru (`/admin/api/tmdb/import`, SSE).
    struct ImportEvent {
        let step: String
        let message: String?
        let id: String?
        let title: String?
        let raw: [String: Any]
    }

    /// Import z TMDB s průběhem. Poslední událost má `step == "done"` (s ID záznamu) nebo `"error"`.
    func importFromTMDB(tmdbID: Int, series: Bool) -> AsyncThrowingStream<ImportEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    var request = try request("/admin/api/tmdb/import", method: "POST",
                                              body: ["tmdb_id": tmdbID, "type": series ? "tv" : "movie"],
                                              auth: true, accept: "text/event-stream")
                    request.timeoutInterval = 600
                    var (bytes, response) = try await URLSession.shared.bytes(for: request)
                    if (response as? HTTPURLResponse)?.statusCode == 401, await renew() {
                        request = try self.request("/admin/api/tmdb/import", method: "POST",
                                                   body: ["tmdb_id": tmdbID, "type": series ? "tv" : "movie"],
                                                   auth: true, accept: "text/event-stream")
                        request.timeoutInterval = 600
                        (bytes, response) = try await URLSession.shared.bytes(for: request)
                    }
                    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                    guard (200..<300).contains(status) else {
                        throw Failure(message: status == 403 ? "Import potřebuje roli Editor."
                                      : "Server odpověděl chybou \(status).")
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
}
