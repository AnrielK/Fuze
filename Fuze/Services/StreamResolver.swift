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
        return try await webshareLink(info)
    }

    private static func webshareLink(_ info: Info) async throws -> URL {
        var request = URLRequest(url: URL(string: "https://webshare.cz/api/file_link/")!, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        let fields = ["wst": info.wst, "ident": info.ident, "download_type": "video_stream",
                      "device_uuid": info.deviceUuid, "device_res_x": "1920", "device_res_y": "1080", "force_https": "1"]
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        request.httpBody = fields.map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? $0.value)" }
            .joined(separator: "&").data(using: .utf8)
        let (data, _) = try await URLSession.shared.data(for: request)
        let xml = String(decoding: data, as: UTF8.self)
        guard value("status", in: xml) == "OK", let link = value("link", in: xml), let url = URL(string: link) else {
            let message = value("message", in: xml) ?? "odkaz se nepodařilo získat"
            // Prošlý token: přihlášení se obnoví v nastavení doplňku.
            throw Failure.webshare(message.lowercased().contains("token") || message.lowercased().contains("login")
                                   ? "\(message). Přihlas se znovu v Nastavení → Doplňky → Nastavení doplňku." : message)
        }
        return url
    }

    private static func value(_ tag: String, in xml: String) -> String? {
        guard let start = xml.range(of: "<\(tag)>"), let end = xml.range(of: "</\(tag)>", range: start.upperBound..<xml.endIndex)
        else { return nil }
        return String(xml[start.upperBound..<end.lowerBound])
            .replacingOccurrences(of: "&amp;", with: "&")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
