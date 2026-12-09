import Foundation

/// Torrenty přes debrid službu TorBox (má i bezplatný plán): torrent se stáhne na
/// jejich server a Fuze dostane obyčejný HTTPS odkaz. Telefon se k torrentové síti
/// vůbec nepřipojuje. Zdroj z doplňku s `infoHash` (Torrentio…) dostane adresu
/// `fuze-torrent://<hash>?…`, kterou při přehrání převede `TorBox.resolve`.
enum TorBox {
    static let scheme = "fuze-torrent"
    private static let keychainKey = "torboxApiKey"
    private static let base = "https://api.torbox.app/v1/api"

    enum Failure: LocalizedError {
        case message(String)
        var errorDescription: String? {
            switch self { case .message(let text): "TorBox: \(text)" }
        }
    }

    static var apiKey: String? {
        get { Keychain.read(keychainKey).flatMap { String(data: $0, encoding: .utf8) }.flatMap { $0.isEmpty ? nil : $0 } }
        set {
            if let newValue, !newValue.isEmpty { _ = Keychain.write(Data(newValue.utf8), for: keychainKey) }
            else { Keychain.delete(keychainKey) }
        }
    }

    static var isConfigured: Bool { apiKey != nil }

    // MARK: Adresa zdroje

    /// `fuze-torrent://<hash>?idx=…&name=…&s=…&e=…&tr=…` – vše, co je potřeba k výběru souboru.
    static func url(for stream: StreamItem, season: Int?, episode: Int?) -> URL? {
        guard let hash = stream.infoHash?.lowercased(), hash.count >= 32 else { return nil }
        var components = URLComponents()
        components.scheme = scheme
        components.host = hash
        var query: [URLQueryItem] = []
        if let idx = stream.fileIdx { query.append(.init(name: "idx", value: String(idx))) }
        if let name = stream.behaviorHints?.filename { query.append(.init(name: "name", value: name)) }
        if let season { query.append(.init(name: "s", value: String(season))) }
        if let episode { query.append(.init(name: "e", value: String(episode))) }
        for tracker in (stream.sources ?? []).filter({ $0.hasPrefix("tracker:") }).prefix(10) {
            query.append(.init(name: "tr", value: String(tracker.dropFirst("tracker:".count))))
        }
        components.queryItems = query
        return components.url
    }

    // MARK: Přehrání

    /// Torrent → přímý odkaz na video. Když ještě není stažený, hlásí průběh.
    static func resolve(_ url: URL) async throws -> URL {
        guard let key = apiKey else {
            throw Failure.message("chybí API klíč. Zadej ho v Nastavení → TorBox.")
        }
        guard let hash = url.host()?.lowercased(),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw Failure.message("neplatný torrent")
        }
        let query = components.queryItems ?? []
        func value(_ name: String) -> String? { query.first { $0.name == name }?.value }

        let torrent = try await torrent(hash: hash, trackers: query.filter { $0.name == "tr" }.compactMap(\.value), key: key)
        guard torrent.downloadPresent else {
            let progress = Int((torrent.progress ?? 0) * 100)
            throw Failure.message("torrent ještě není v TorBoxu (není v mezipaměti) – stahuje se, \(progress) %. Zkus to za chvíli.")
        }
        guard let file = pickFile(torrent.files, name: value("name"), season: value("s").flatMap(Int.init),
                                  episode: value("e").flatMap(Int.init)) else {
            throw Failure.message("v torrentu není žádné video")
        }
        var link = URLComponents(string: "\(base)/torrents/requestdl")!
        link.queryItems = [.init(name: "token", value: key), .init(name: "torrent_id", value: String(torrent.id)),
                           .init(name: "file_id", value: String(file.id)), .init(name: "redirect", value: "false")]
        let data: String = try await request(link.url!, key: key)
        guard let result = URL(string: data) else { throw Failure.message("TorBox nevrátil odkaz") }
        return result
    }

    /// Které hashe má TorBox v mezipaměti (přehrají se hned).
    static func cached(_ hashes: [String]) async -> Set<String> {
        guard let key = apiKey, !hashes.isEmpty else { return [] }
        var components = URLComponents(string: "\(base)/torrents/checkcached")!
        components.queryItems = [.init(name: "format", value: "list"), .init(name: "list_files", value: "false")]
        var request = URLRequest(url: components.url!, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["hashes": Array(Set(hashes.map { $0.lowercased() }))])
        struct Item: Decodable { let hash: String }
        guard let items: [Item] = try? await send(request) else { return [] }
        return Set(items.map { $0.hash.lowercased() })
    }

    /// Ověří klíč (údaje o účtu).
    static func verify(_ key: String) async throws -> String {
        struct User: Decodable { let email: String?; let plan: Int? }
        let user: User = try await request(URL(string: "\(base)/user/me")!, key: key)
        let plans = [0: "Free", 1: "Essential", 2: "Pro", 3: "Standard"]
        return [user.email, user.plan.flatMap { plans[$0] }].compactMap { $0 }.joined(separator: " · ")
    }

    // MARK: Torrent v účtu

    struct File: Decodable {
        let id: Int
        let name: String?
        let shortName: String?
        let size: Int64?
    }

    struct Torrent: Decodable {
        let id: Int
        let hash: String?
        let downloadPresent: Bool
        let progress: Double?
        let files: [File]

        private enum CodingKeys: String, CodingKey { case id, hash, downloadPresent, progress, files }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(Int.self, forKey: .id)
            hash = try? c.decode(String.self, forKey: .hash)
            downloadPresent = (try? c.decode(Bool.self, forKey: .downloadPresent)) ?? false
            progress = try? c.decode(Double.self, forKey: .progress)
            files = (try? c.decode([File].self, forKey: .files)) ?? []
        }
    }

    /// Najde torrent v účtu, jinak ho přidá (z mezipaměti TorBoxu je hned hotový).
    private static func torrent(hash: String, trackers: [String], key: String) async throws -> Torrent {
        if let existing = try? await myList(key: key).first(where: { $0.hash?.lowercased() == hash }) {
            return existing
        }
        var magnet = "magnet:?xt=urn:btih:\(hash)"
        for tracker in trackers {
            magnet += "&tr=" + (tracker.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? tracker)
        }
        var request = URLRequest(url: URL(string: "\(base)/torrents/createtorrent")!, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        let boundary = "fuze-\(UUID().uuidString)"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        var body = ""
        for (name, value) in [("magnet", magnet), ("allow_zip", "false")] {
            body += "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n"
        }
        body += "--\(boundary)--\r\n"
        request.httpBody = Data(body.utf8)
        struct Created: Decodable { let torrentId: Int?; let queuedId: Int? }
        let created: Created
        do {
            created = try await send(request)
        } catch Failure.message(let text) where text.contains("ACTIVE_LIMIT") || text.lowercased().contains("limit") {
            throw Failure.message("plný limit aktivních torrentů v účtu (bezplatný plán má málo míst). Smaž některý na torbox.app.")
        }
        guard let id = created.torrentId else {
            throw Failure.message("torrent je ve frontě TorBoxu. Zkus to za chvíli.")
        }
        guard let added = try await myList(key: key).first(where: { $0.id == id }) else {
            throw Failure.message("torrent se nepodařilo přidat")
        }
        return added
    }

    private static func myList(key: String) async throws -> [Torrent] {
        var components = URLComponents(string: "\(base)/torrents/mylist")!
        components.queryItems = [.init(name: "bypass_cache", value: "true"), .init(name: "limit", value: "1000")]
        return try await request(components.url!, key: key)
    }

    // MARK: Výběr souboru

    private static let videoExtensions: Set<String> = ["mkv", "mp4", "m4v", "avi", "mov", "ts", "m2ts", "wmv", "webm", "mpg", "mpeg"]

    /// Podle názvu souboru od doplňku, u seriálu podle SxxEyy, jinak největší video.
    static func pickFile(_ files: [File], name: String?, season: Int?, episode: Int?) -> File? {
        let videos = files.filter { file in
            let ext = ((file.shortName ?? file.name ?? "") as NSString).pathExtension.lowercased()
            return videoExtensions.contains(ext) && !(file.name ?? "").lowercased().contains("sample")
        }.sorted { ($0.size ?? 0) > ($1.size ?? 0) }
        func normalized(_ text: String) -> String { text.lowercased().filter { $0.isLetter || $0.isNumber } }
        if let name, !name.isEmpty {
            let target = normalized((name as NSString).lastPathComponent)
            if let match = videos.first(where: { normalized((($0.name ?? "") as NSString).lastPathComponent) == target }) {
                return match
            }
        }
        if let season, let episode {
            let patterns = [String(format: "s%02de%02d", season, episode), String(format: "%dx%02d", season, episode)]
            if let match = videos.first(where: { file in
                let lower = (file.name ?? "").lowercased()
                return patterns.contains { lower.contains($0) }
            }) { return match }
        }
        return videos.first
    }

    // MARK: HTTP

    private struct Envelope<T: Decodable>: Decodable {
        let success: Bool?
        let error: String?
        let detail: String?
        let data: T?
    }

    private static func request<T: Decodable>(_ url: URL, key: String) async throws -> T {
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        return try await send(request)
    }

    private static func send<T: Decodable>(_ request: URLRequest) async throws -> T {
        let (data, response) = try await URLSession.shared.data(for: request)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let envelope = try? decoder.decode(Envelope<T>.self, from: data)
        if let envelope, envelope.success == true, let value = envelope.data { return value }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let reason = [envelope?.error, envelope?.detail].compactMap { $0 }.joined(separator: " – ")
        throw Failure.message(reason.isEmpty ? "chyba \(status)" : reason)
    }
}
