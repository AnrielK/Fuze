import Foundation

// Datové typy veřejného addon protokolu (kompatibilního se Stremio).

struct Manifest: Decodable, Hashable {
    let id: String
    let name: String
    let version: String?
    let description: String?
    let types: [String]
    let idPrefixes: [String]?
    let resources: [Resource]
    let catalogs: [Catalog]
    /// Nastavitelné volby addonu (Stremio SDK); hodnoty jsou zakódované v adrese.
    let config: [ConfigField]
    let behaviorHints: Hints?

    struct Hints: Decodable, Hashable {
        let configurable: Bool?
        let configurationRequired: Bool?
    }

    /// Volba v nastavení addonu: text, číslo, heslo, zaškrtávátko nebo výběr.
    struct ConfigField: Decodable, Hashable {
        let key: String
        let type: String
        let title: String?
        let defaultValue: String?
        let options: [String]
        let required: Bool

        private enum Keys: String, CodingKey { case key, type, title, `default`, options, required }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: Keys.self)
            key = try c.decode(String.self, forKey: .key)
            type = (try? c.decode(String.self, forKey: .type)) ?? "text"
            title = try? c.decode(String.self, forKey: .title)
            // Výchozí hodnota bývá text, číslo i true/false.
            defaultValue = (try? c.decode(String.self, forKey: .default))
                ?? (try? c.decode(Bool.self, forKey: .default)).map { $0 ? "true" : "false" }
                ?? (try? c.decode(Double.self, forKey: .default)).map { $0.formatted(.number.grouping(.never)) }
            options = (try? c.decode([String].self, forKey: .options)) ?? []
            required = (try? c.decode(Bool.self, forKey: .required)) ?? false
        }
    }

    /// Addon má vlastní stránku s nastavením (`/configure`).
    var isConfigurable: Bool { behaviorHints?.configurable == true || behaviorHints?.configurationRequired == true || !config.isEmpty }

    /// Položka `resources` je buď řetězec, nebo objekt.
    struct Resource: Decodable, Hashable {
        let name: String
        let types: [String]?
        let idPrefixes: [String]?

        private enum Keys: String, CodingKey { case name, types, idPrefixes }

        init(from decoder: Decoder) throws {
            if let single = try? decoder.singleValueContainer().decode(String.self) {
                name = single
                types = nil
                idPrefixes = nil
                return
            }
            let c = try decoder.container(keyedBy: Keys.self)
            name = try c.decode(String.self, forKey: .name)
            types = try c.decodeIfPresent([String].self, forKey: .types)
            idPrefixes = try c.decodeIfPresent([String].self, forKey: .idPrefixes)
        }
    }

    struct Catalog: Decodable, Hashable {
        let type: String
        let id: String
        let name: String?
        let extra: [Extra]?
        let extraRequired: [String]?
        let extraSupported: [String]?

        struct Extra: Decodable, Hashable {
            let name: String
            let isRequired: Bool?
        }

        var requiresInput: Bool {
            (extra?.contains { $0.isRequired == true } ?? false) || !(extraRequired ?? []).isEmpty
        }

        var supportsSearch: Bool {
            let names = (extra?.map(\.name) ?? []) + (extraSupported ?? [])
            let required = (extra?.filter { $0.isRequired == true }.map(\.name) ?? []) + (extraRequired ?? [])
            return names.contains("search") && required.allSatisfy { $0 == "search" }
        }

        var supportsSkip: Bool {
            ((extra?.map(\.name) ?? []) + (extraSupported ?? [])).contains("skip")
        }
    }

    private enum Keys: String, CodingKey {
        case id, name, version, description, types, idPrefixes, resources, catalogs, config, behaviorHints
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        version = try c.decodeIfPresent(String.self, forKey: .version)
        description = try c.decodeIfPresent(String.self, forKey: .description)
        types = try c.decodeIfPresent([String].self, forKey: .types) ?? []
        idPrefixes = try c.decodeIfPresent([String].self, forKey: .idPrefixes)
        resources = try c.decodeIfPresent([Resource].self, forKey: .resources) ?? []
        catalogs = try c.decodeIfPresent([Catalog].self, forKey: .catalogs) ?? []
        config = (try? c.decodeIfPresent([Lossy<ConfigField>].self, forKey: .config))?.compactMap(\.value) ?? []
        behaviorHints = try? c.decodeIfPresent(Hints.self, forKey: .behaviorHints)
    }

    /// Umí addon obsloužit daný zdroj pro tento typ a ID?
    func handles(_ resource: String, type: String, id: String) -> Bool {
        guard let match = resources.first(where: { $0.name == resource }) else { return false }
        let allowedTypes = match.types ?? types
        guard allowedTypes.isEmpty || allowedTypes.contains(type) else { return false }
        guard let prefixes = match.idPrefixes ?? idPrefixes, !prefixes.isEmpty else { return true }
        return prefixes.contains { id.hasPrefix($0) }
    }
}

/// Prvek, jehož chybné dekódování neshodí celé pole.
struct Lossy<T: Decodable>: Decodable {
    let value: T?
    init(from decoder: Decoder) throws { value = try? T(from: decoder) }
}

struct MetaPreview: Codable, Hashable {
    let id: String
    let type: String
    let name: String
    let poster: String?
    let background: String?
    let logo: String?
    let releaseInfo: String?

    var year: String? { releaseInfo.map { String($0.prefix(4)) } }

    private enum CodingKeys: String, CodingKey { case id, type, name, poster, background, logo, releaseInfo }
    private enum ExtraKeys: String, CodingKey { case imdbID = "imdb_id" }

    init(id: String, type: String, name: String, poster: String?,
         background: String? = nil, logo: String? = nil, releaseInfo: String? = nil) {
        self.id = id
        self.type = type
        self.name = name
        self.poster = poster
        self.background = background
        self.logo = logo
        self.releaseInfo = releaseInfo
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        type = try c.decode(String.self, forKey: .type)
        name = try c.decode(String.self, forKey: .name)
        // Stream Cinema má čistá id (scc:<oid>); IMDb id posílá zvlášť → zapamatovat pro TMDB/Trakt.
        if let imdb = try? decoder.container(keyedBy: ExtraKeys.self).decode(String.self, forKey: .imdbID) {
            IMDbRegistry.remember(imdb, for: id)
        }
        poster = try? c.decode(String.self, forKey: .poster)
        background = try? c.decode(String.self, forKey: .background)
        logo = try? c.decode(String.self, forKey: .logo)
        // Některé addony posílají rok jako číslo.
        releaseInfo = (try? c.decode(String.self, forKey: .releaseInfo))
            ?? (try? c.decode(Int.self, forKey: .releaseInfo)).map(String.init)
    }
}

struct CatalogResponse: Decodable { let metas: [Lossy<MetaPreview>]? }

struct MetaDetail: Decodable {
    let name: String
    let description: String?
    let poster: String?
    let background: String?
    let logo: String?
    let releaseInfo: String?
    let genres: [String]?
    let imdbRating: String?
    let runtime: String?
    let cast: [String]?
    let director: [String]?
    let imdbID: String?
    let trailerStreams: [Lossy<Trailer>]?
    let videos: [Lossy<Video>]?
    /// Rozšíření (scc-api, Nuvio): videa s typem, herci s fotkami, další údaje.
    let trailers: [Lossy<TypedVideo>]?
    let people: [Person]
    let writer: [String]?
    let country: String?
    let language: String?
    let released: String?
    let certification: String?
    let network: String?
    let budget: Int64?
    let revenue: Int64?

    /// Video s druhem (trailer, teaser, klip…), YouTube klíč.
    struct TypedVideo: Decodable, Hashable {
        let key: String
        let name: String?
        let type: String?
    }

    /// Herec z `app_extras.cast`.
    struct Person: Decodable, Hashable {
        let name: String
        let character: String?
        let photo: String?
        let tmdbId: Int?

        private enum Keys: String, CodingKey { case name, character, photo, tmdbId = "tmdb_id" }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: Keys.self)
            name = try c.decode(String.self, forKey: .name)
            character = try? c.decode(String.self, forKey: .character)
            photo = try? c.decode(String.self, forKey: .photo)
            tmdbId = (try? c.decode(Int.self, forKey: .tmdbId)) ?? (try? c.decode(String.self, forKey: .tmdbId)).flatMap(Int.init)
        }
    }

    private struct Extras: Decodable { let cast: [Lossy<Person>]? }

    struct Trailer: Decodable, Hashable {
        let title: String?
        let ytId: String
    }

    struct Video: Decodable, Hashable {
        let id: String
        let title: String?
        let name: String?
        let season: Int?
        let episode: Int?
        let number: Int?
        let released: String?
        let thumbnail: String?
        let overview: String?

        var order: (Int, Int) { (season ?? 0, episode ?? number ?? 0) }

        /// Neznámé datum se bere jako vydané.
        var isReleased: Bool {
            guard let released else { return true }
            let date = (try? Date(released, strategy: .iso8601))
                ?? (try? Date(released, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
            return date.map { $0 <= .now } ?? true
        }

        var label: String {
            let text = title ?? name ?? id
            guard let ep = episode ?? number else { return text }
            return "\(ep). \(text)"
        }
    }

    /// Speciály (řada 0) navazují jen na sebe, běžné díly speciály přeskakují.
    func episode(after id: String) -> Video? {
        let all = videos?.compactMap(\.value) ?? []
        guard let current = all.first(where: { $0.id == id }) else { return nil }
        let isSpecial = current.order.0 == 0
        return all.filter { ($0.order.0 == 0) == isSpecial && $0.order > current.order && $0.isReleased }
            .min { $0.order < $1.order }
    }

    private enum Keys: String, CodingKey {
        case id, name, description, poster, background, logo, releaseInfo, genres, imdbRating, runtime, videos
        case cast, director, trailerStreams
        case trailers, writer, country, language, released, certification, network, budget, revenue
        case appExtras = "app_extras"
        case imdbID = "imdb_id"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        name = try c.decode(String.self, forKey: .name)
        description = try? c.decode(String.self, forKey: .description)
        poster = try? c.decode(String.self, forKey: .poster)
        background = try? c.decode(String.self, forKey: .background)
        logo = try? c.decode(String.self, forKey: .logo)
        genres = try? c.decode([String].self, forKey: .genres)
        imdbRating = (try? c.decode(String.self, forKey: .imdbRating))
            ?? (try? c.decode(Double.self, forKey: .imdbRating)).map { String($0) }
        runtime = try? c.decode(String.self, forKey: .runtime)
        cast = try? c.decode([String].self, forKey: .cast)
        director = try? c.decode([String].self, forKey: .director)
        imdbID = try? c.decode(String.self, forKey: .imdbID)
        if let imdbID, let id = try? c.decode(String.self, forKey: .id) { IMDbRegistry.remember(imdbID, for: id) }
        trailerStreams = try? c.decode([Lossy<Trailer>].self, forKey: .trailerStreams)
        trailers = try? c.decode([Lossy<TypedVideo>].self, forKey: .trailers)
        people = (try? c.decode(Extras.self, forKey: .appExtras))?.cast?.compactMap(\.value) ?? []
        writer = try? c.decode([String].self, forKey: .writer)
        country = try? c.decode(String.self, forKey: .country)
        language = try? c.decode(String.self, forKey: .language)
        released = try? c.decode(String.self, forKey: .released)
        certification = try? c.decode(String.self, forKey: .certification)
        network = try? c.decode(String.self, forKey: .network)
        budget = (try? c.decode(Int64.self, forKey: .budget))
            ?? (try? c.decode(Double.self, forKey: .budget)).map { Int64($0) }
        revenue = (try? c.decode(Int64.self, forKey: .revenue))
            ?? (try? c.decode(Double.self, forKey: .revenue)).map { Int64($0) }
        // Některé addony posílají rok jako číslo.
        releaseInfo = (try? c.decode(String.self, forKey: .releaseInfo))
            ?? (try? c.decode(Int.self, forKey: .releaseInfo)).map(String.init)
        videos = try? c.decode([Lossy<Video>].self, forKey: .videos)
    }
}

struct MetaResponse: Decodable { let meta: MetaDetail }

struct StreamItem: Decodable, Hashable {
    let url: String?
    let externalUrl: String?
    /// Torrent (Torrentio…): přehraje se přes TorBox.
    let infoHash: String?
    let fileIdx: Int?
    let sources: [String]?
    let name: String?
    let title: String?
    let description: String?
    let behaviorHints: BehaviorHints?

    struct BehaviorHints: Decodable, Hashable {
        let bingeGroup: String?
        let proxyHeaders: ProxyHeaders?
        /// Služba u Stream Cinema (webshare / fastshare / hellspy).
        let provider: String?
        /// Název souboru v torrentu (podle něj se v TorBoxu vybere soubor).
        let filename: String?

        struct ProxyHeaders: Decodable, Hashable { let request: [String: String]? }
    }

    var headers: [String: String] { behaviorHints?.proxyHeaders?.request ?? [:] }

    /// Název služby, podle které se streamy jednoho doplňku dělí: z `behaviorHints.provider`,
    /// jinak z „〈Webshare〉“ v názvu. Nil = bez služby (skupinou je doplněk).
    var serviceName: String? {
        if let provider = behaviorHints?.provider, !provider.isEmpty {
            return ["webshare": "Webshare", "fastshare": "Fastshare", "hellspy": "Hellspy"][provider.lowercased()]
                ?? provider.capitalized
        }
        guard let name, let start = name.firstIndex(of: "〈"), let end = name[start...].firstIndex(of: "〉") else { return nil }
        let value = name[name.index(after: start)..<end].trimmingCharacters(in: .whitespaces)
        return value.isEmpty ? nil : value
    }
}

struct StreamResponse: Decodable { let streams: [Lossy<StreamItem>]? }

struct SubtitleItem: Decodable, Hashable {
    let url: String
    let lang: String
    /// Jen pro vlastní zdroje (WebDAV); z odpovědi addonu se nenačítá.
    var headers: [String: String] = [:]

    private enum CodingKeys: String, CodingKey { case url, lang }

    var languageName: String { Locale.current.localizedString(forLanguageCode: lang) ?? lang }
}

struct SubtitleResponse: Decodable { let subtitles: [Lossy<SubtitleItem>]? }


/// IMDb id titulů z doplňků, které ho nemají v id (Stream Cinema: `scc:<oid>` + `imdb_id`).
/// Uloží se natrvalo, ať knihovna a Pokračovat najdou TMDB/Trakt i po restartu.
enum IMDbRegistry {
    private static let key = "imdbRegistry"
    private static let lock = NSLock()
    nonisolated(unsafe) private static var map: [String: String] = UserDefaults.standard.dictionary(forKey: key) as? [String: String] ?? [:]

    static func remember(_ imdb: String, for id: String) {
        guard imdb.hasPrefix("tt"), !id.contains(imdb) else { return }
        let base = baseID(id)
        lock.lock()
        defer { lock.unlock() }
        guard map[base] != imdb else { return }
        map[base] = imdb
        UserDefaults.standard.set(map, forKey: key)
    }

    static func lookup(_ id: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return map[baseID(id)]
    }

    /// `scc:<oid>:1:2` (epizoda) → `scc:<oid>`.
    private static func baseID(_ id: String) -> String {
        guard id.hasPrefix("scc:") else { return id }
        return id.split(separator: ":").prefix(2).joined(separator: ":")
    }
}
