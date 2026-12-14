import Foundation

enum AddonError: LocalizedError {
    case invalidURL
    case badStatus(Int)

    var errorDescription: String? {
        switch self {
        case .invalidURL: "Neplatná adresa addonu."
        case .badStatus(let code): "Addon odpověděl chybou HTTP \(code)."
        }
    }
}

struct AddonClient {
    private static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 60
        return URLSession(configuration: config)
    }()

    /// Zahodí odpovědi uložené podle Cache-Control (scc-api posílá u katalogů max-age=300),
    /// aby se změna v databázi ukázala hned.
    static func clearHTTPCache() {
        session.configuration.urlCache?.removeAllCachedResponses()
        URLCache.shared.removeAllCachedResponses()
    }

    /// Přijme adresu manifestu, kořen addonu i odkaz `stremio://` a vrátí kořen bez koncového lomítka.
    static func baseURL(from input: String) throws -> String {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("stremio://") { text = "https://" + text.dropFirst("stremio://".count) }
        if text.hasSuffix("/manifest.json") { text.removeLast("/manifest.json".count) }
        while text.hasSuffix("/") { text.removeLast() }
        guard let url = URL(string: text), ["http", "https"].contains(url.scheme?.lowercased()), url.host() != nil else {
            throw AddonError.invalidURL
        }
        return text
    }

    private static func encode(_ segment: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#&=%+")
        return segment.addingPercentEncoding(withAllowedCharacters: allowed) ?? segment
    }

    static let timeoutKey = "addonTimeout"
    /// Jak dlouho se čeká na odpověď addonu (Nastavení → Doplňky).
    static var timeout: TimeInterval {
        let value = UserDefaults.standard.double(forKey: timeoutKey)
        return value > 0 ? value : 30
    }

    private static func data(_ string: String, timeout: TimeInterval = AddonClient.timeout) async throws -> Data {
        guard let url = URL(string: string) else { throw AddonError.invalidURL }
        let (data, response) = try await session.data(for: URLRequest(url: url, timeoutInterval: timeout))
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw AddonError.badStatus(http.statusCode)
        }
        return data
    }

    private static func get<T: Decodable>(_ string: String) async throws -> T {
        try JSONDecoder().decode(T.self, from: try await data(string))
    }

    static func manifest(base: String) async throws -> (Manifest, Data) {
        // Uspaný server (např. bezplatný hosting) potřebuje na probuzení i desítky sekund.
        let raw = try await data("\(base)/manifest.json", timeout: 75)
        return (try JSONDecoder().decode(Manifest.self, from: raw), raw)
    }

    static func catalog(base: String, type: String, id: String,
                        search: String? = nil, skip: Int? = nil, tag: String? = nil) async throws -> [MetaPreview] {
        var path = "\(base)/catalog/\(encode(type))/\(encode(id))"
        var extras: [String] = []
        if let tag { extras.append("tag=\(encode(tag))") }
        if let search { extras.append("search=\(encode(search))") }
        if let skip { extras.append("skip=\(skip)") }
        if !extras.isEmpty { path += "/" + extras.joined(separator: "&") }
        let response: CatalogResponse = try await get(path + ".json")
        return response.metas?.compactMap(\.value) ?? []
    }

    static func meta(base: String, type: String, id: String) async throws -> MetaDetail {
        let response: MetaResponse = try await get("\(base)/meta/\(encode(type))/\(encode(id)).json")
        return response.meta
    }

    static func subtitles(base: String, type: String, id: String) async throws -> [SubtitleItem] {
        let response: SubtitleResponse = try await get("\(base)/subtitles/\(encode(type))/\(encode(id)).json")
        return response.subtitles?.compactMap(\.value) ?? []
    }

    static func streams(base: String, type: String, id: String) async throws -> [StreamItem] {
        let response: StreamResponse = try await get("\(base)/stream/\(encode(type))/\(encode(id)).json")
        return response.streams?.compactMap(\.value) ?? []
    }
}
