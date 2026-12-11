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

    private struct Direct: Decodable {
        let provider: String?
        let url: String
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
        if url.scheme == TorBox.scheme {
            // Torrent: přes TorBox, nebo vestavěným klientem v telefonu.
            return TorrentEngine.source == .torbox ? try await TorBox.resolve(url) : try TorrentEngine.localURL(for: url)
        }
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
        // Fastshare / Hellspy: server vrátí přímý odkaz (bez přesměrování). Přehrávač pak posílá
        // hlavičky doplňku (u Fastshare cookie s přihlášením) rovnou na cíl – AVPlayer/URLSession
        // vlastní Cookie hlavičku přes přesměrování spolehlivě nepřenese.
        if let direct = try? decoder.decode(Direct.self, from: data), direct.provider != "webshare",
           let target = URL(string: direct.url), ["http", "https"].contains(target.scheme?.lowercased()) {
            return target
        }
        guard let info = try? decoder.decode(Info.self, from: data), info.provider == "webshare" else { return url }

        if info.tokenAlive == false {
            throw Failure.webshare("přihlášení v doplňku propadlo. Přihlas se znovu v Nastavení → Doplňky → "
                                   + "Stream Cinema → Nastavení (Otevřít stránku nastavení).")
        }
        // Odkaz z telefonu; když ho Webshare telefonu nevydá (přihlášení z doplňku z jiné
        // IP adresy apod.), přehraje se přesměrováním ze serveru jako ve Stremiu a Fusion.
        if let link = try? await webshareLink(ident: info.ident, token: info.wst, device: info.deviceUuid) {
            return link
        }
        return url
    }

    private static func webshareLink(ident: String, token: String, device: String) async throws -> URL {
        func link(_ type: String) async throws -> URL {
            let xml = try await post("/file_link/", ["wst": token, "ident": ident, "download_type": type,
                                                     "device_uuid": device, "device_res_x": "1920",
                                                     "device_res_y": "1080", "force_https": "1"])
            guard value("status", in: xml) == "OK", let link = value("link", in: xml), let url = URL(string: link) else {
                throw Failure.webshare(value("message", in: xml) ?? "odkaz se nepodařilo získat")
            }
            return url
        }
        func isFree(_ url: URL) -> Bool { url.host()?.hasPrefix("free.") == true }
        let stream = try await link("video_stream")
        guard isFree(stream) else { return stream }
        // U některých souborů Webshare pro video_stream vydá free uzel i s VIP,
        // file_download ale VIP odkaz dá (stejně jako v iOS-SCC).
        if let download = try? await link("file_download"), !isFree(download) { return download }
        // Free oběma cestami: rozhodne stav účtu.
        let user = (try? await post("/user_data/", ["wst": token])) ?? ""
        if value("status", in: user) == "OK" {
            if value("vip", in: user) != "1" {
                throw Failure.webshare("účet „\(value("username", in: user) ?? "?")“ nemá aktivní VIP, bez něj Webshare nepřehraje.")
            }
            throw Failure.webshare("tento soubor Webshare vydává jen do neplacené fronty (VIP \(value("vip_days", in: user) ?? "?") dní). Zkus jiný zdroj.")
        }
        // Diagnostika: co Webshare k přihlášení z telefonu řekl.
        let detail = [value("status", in: user), value("code", in: user), value("message", in: user)]
            .compactMap { $0 }.joined(separator: " ")
        throw Failure.webshare("přihlášení z doplňku Webshare z telefonu nepřijal (\(detail.isEmpty ? "bez odpovědi" : detail)). "
                               + "Přihlas se znovu v Nastavení → Doplňky → Stream Cinema → Nastavení.")
    }

    private static func value(_ tag: String, in xml: String) -> String? {
        guard let start = xml.range(of: "<\(tag)>"), let end = xml.range(of: "</\(tag)>", range: start.upperBound..<xml.endIndex)
        else { return nil }
        return String(xml[start.upperBound..<end.lowerBound])
            .replacingOccurrences(of: "&amp;", with: "&")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func post(_ path: String, _ fields: [String: String]) async throws -> String {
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
