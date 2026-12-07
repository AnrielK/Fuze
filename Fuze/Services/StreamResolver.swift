import Foundation

/// Webshare odkaz z `/file_link/` je vázaný na IP adresu, pro kterou byl vydán.
/// Addon Stream Cinema (scc-api) ho na serveru vydat může, ale telefon by ho pak
/// nepřehrál (Webshare přesměruje na stránku souboru). Fuze proto u adres
/// `…/stremio/<klíč>/play/<id>` požádá server jen o podklady (`?client=1`:
/// ident, token z nastavení doplňku, device_uuid) a odkaz si vyžádá sám,
/// stejně jako iOS-SCC.
enum StreamResolver {
    enum Failure: LocalizedError {
        case webshare(String)
        var errorDescription: String? {
            switch self {
            case .webshare(let message): "Webshare: \(message)"
            }
        }
    }

    private struct Info: Decodable {
        let provider: String
        let ident: String
        let wst: String
        let deviceUuid: String
        /// Platí přihlášení z nastavení doplňku? (Starší server pole neposílá.)
        let tokenAlive: Bool?
    }

    /// Adresa k přehrání. Jiné adresy než scc-api `/play/` vrací beze změny;
    /// když server o klientské přehrání neví (starší verze), zůstane přesměrování.
    static func resolve(_ url: URL) async throws -> URL {
        guard url.path.contains("/stremio/"), url.path.contains("/play/"),
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        components.queryItems = (components.queryItems ?? []) + [URLQueryItem(name: "client", value: "1")]
        guard let infoURL = components.url else { return url }
        var request = URLRequest(url: infoURL, timeoutInterval: 20)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type")?.contains("json") == true else {
            return url
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let info = try? decoder.decode(Info.self, from: data), info.provider == "webshare" else { return url }

        // Vlastní účet ve Fuze má přednost: umí se znovu přihlásit, když token vyprší.
        // Token z nastavení doplňku vydal server a obnovit ho nejde (propadlý Webshare
        // nehlásí, jen požadavek obslouží jako nepřihlášený).
        if WebshareAccount.isConfigured {
            let token = try await WebshareAccount.token()
            do {
                return try await webshareLink(ident: info.ident, token: token, device: info.deviceUuid)
            } catch {
                let fresh = try await WebshareAccount.token(forceLogin: true)
                return try await webshareLink(ident: info.ident, token: fresh, device: info.deviceUuid)
            }
        }
        if info.tokenAlive == false {
            throw Failure.webshare("přihlášení v nastavení doplňku propadlo. Přihlas se znovu v Nastavení → Doplňky → "
                                   + "Nastavení doplňku, nebo přidej svůj účet v Nastavení → Účty → Webshare (Fuze se pak přihlašuje sama).")
        }
        do {
            return try await webshareLink(ident: info.ident, token: info.wst, device: info.deviceUuid)
        } catch {
            throw Failure.webshare("\(error.localizedDescription.replacingOccurrences(of: "Webshare: ", with: "")) "
                                   + "Přidej svůj Webshare účet v Nastavení → Účty → Webshare, Fuze se pak přihlašuje sama.")
        }
    }

    private static func webshareLink(ident: String, token: String, device: String) async throws -> URL {
        let xml = try await WebshareAccount.post("/file_link/", ["wst": token, "ident": ident, "download_type": "video_stream",
                                                                "device_uuid": device, "device_res_x": "1920",
                                                                "device_res_y": "1080", "force_https": "1"])
        guard value("status", in: xml) == "OK", let link = value("link", in: xml), let url = URL(string: link) else {
            throw Failure.webshare(value("message", in: xml) ?? "odkaz se nepodařilo získat")
        }
        // Free uzel vede na stránku s frontou místo videa (účet bez VIP nebo propadlé přihlášení).
        if url.host()?.hasPrefix("free.") == true {
            throw Failure.webshare("Webshare vydal odkaz bez VIP (přihlášení propadlo nebo účet nemá VIP).")
        }
        return url
    }

    static func value(_ tag: String, in xml: String) -> String? {
        guard let start = xml.range(of: "<\(tag)>"), let end = xml.range(of: "</\(tag)>", range: start.upperBound..<xml.endIndex)
        else { return nil }
        return String(xml[start.upperBound..<end.lowerBound])
            .replacingOccurrences(of: "&amp;", with: "&")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Vlastní Webshare účet ve Fuze (jako v iOS-SCC): jméno a heslo v Keychainu,
/// token se ověří a při propadnutí se přihlásí znovu.
enum WebshareAccount {
    static let userKey = "webshareUser"
    private static let passwordKey = "websharePassword"
    private static let tokenKey = "webshareToken"

    static var username: String? { read(userKey) }
    static var isConfigured: Bool { read(userKey) != nil && read(passwordKey) != nil }

    private static func read(_ key: String) -> String? {
        Keychain.read(key).flatMap { String(data: $0, encoding: .utf8) }.flatMap { $0.isEmpty ? nil : $0 }
    }

    private static func write(_ value: String?, _ key: String) {
        if let value, !value.isEmpty { _ = Keychain.write(Data(value.utf8), for: key) } else { Keychain.delete(key) }
    }

    /// Přihlásí se a údaje uloží (jen když přihlášení projde).
    static func login(username: String, password: String) async throws {
        write(nil, tokenKey)
        let saltXML = try await post("/salt/", ["username_or_email": username])
        guard let salt = StreamResolver.value("salt", in: saltXML), !salt.isEmpty else {
            throw StreamResolver.Failure.webshare(StreamResolver.value("message", in: saltXML) ?? "nelze získat salt")
        }
        let xml = try await post("/login/", ["username_or_email": username, "keep_logged_in": "1",
                                             "password": MD5Crypt.webshareHashedPassword(password: password, salt: salt)])
        guard StreamResolver.value("status", in: xml) == "OK", let token = StreamResolver.value("token", in: xml) else {
            throw StreamResolver.Failure.webshare(StreamResolver.value("message", in: xml) ?? "přihlášení se nepovedlo")
        }
        write(username, userKey)
        write(password, passwordKey)
        write(token, tokenKey)
    }

    static func logout() {
        write(nil, userKey)
        write(nil, passwordKey)
        write(nil, tokenKey)
    }

    /// Platný token: uložený se ověří přes /user_data/, jinak nové přihlášení.
    static func token(forceLogin: Bool = false) async throws -> String {
        if !forceLogin, let token = read(tokenKey) {
            let xml = try? await post("/user_data/", ["wst": token])
            if let xml, StreamResolver.value("status", in: xml) == "OK" { return token }
        }
        guard let user = read(userKey), let password = read(passwordKey) else {
            throw StreamResolver.Failure.webshare("Webshare účet není nastavený.")
        }
        try await login(username: user, password: password)
        guard let token = read(tokenKey) else { throw StreamResolver.Failure.webshare("přihlášení se nepovedlo") }
        return token
    }

    /// Stav účtu pro Nastavení: VIP do kdy.
    static func vipUntil() async -> String? {
        guard let token = try? await token(), let xml = try? await post("/user_data/", ["wst": token]) else { return nil }
        return StreamResolver.value("vip_until", in: xml)
    }

    static func post(_ path: String, _ fields: [String: String]) async throws -> String {
        var request = URLRequest(url: URL(string: "https://webshare.cz/api" + path)!, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        request.httpBody = fields.map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? $0.value)" }
            .joined(separator: "&").data(using: .utf8)
        let (data, _) = try await URLSession.shared.data(for: request)
        return String(decoding: data, as: UTF8.self)
    }
}
