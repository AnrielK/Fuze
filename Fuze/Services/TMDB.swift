import Foundation
import Observation

struct TMDBInfo {
    let id: Int
    let isSeries: Bool
    let title: String?
    let overview: String?
    let year: String?
    let rating: Double?
    let genres: [String]
    let backdrop: URL?
    let logo: URL?
    /// Plakát bez textu; na výšku se hodí lépe než širokoúhlé pozadí.
    let textlessPoster: URL?
    let runtime: Int?
    let status: String?
    let countries: [String]
    let companies: [String]
    let budget: Int64?
    let revenue: Int64?
    let cast: [TMDBPerson]
    /// Štáb s profesí (režie, scénář, produkce…).
    var crew: [TMDBPerson] = []
    var imdbID: String?
    var votes: Int?
    var certification: String?
    var collectionID: Int?
    var trailers: [TMDBVideo] = []
    var related: [MetaPreview] = []
    var reviews: [TMDBReview] = []

    var heroImage: URL? { textlessPoster ?? backdrop }

    var runtimeText: String? {
        guard let runtime, runtime > 0 else { return nil }
        return Duration.seconds(runtime * 60).formatted(.units(allowed: [.hours, .minutes], width: .abbreviated))
    }

    var about: [(String, String)] {
        var rows: [(String, String)] = []
        if let status { rows.append(("Stav", Self.statusNames[status] ?? status)) }
        if let runtimeText { rows.append(("Délka", runtimeText)) }
        if !countries.isEmpty { rows.append(("Země", countries.joined(separator: ", "))) }
        if !companies.isEmpty { rows.append(("Produkce", companies.prefix(3).joined(separator: ", "))) }
        if let budget, budget > 0 { rows.append(("Rozpočet", Self.money(budget))) }
        if let revenue, revenue > 0 { rows.append(("Tržby", Self.money(revenue))) }
        return rows
    }

    static func money(_ value: Int64) -> String {
        "$" + Double(value).formatted(.number.notation(.compactName).precision(.fractionLength(0...1)))
    }

    private static let statusNames = [
        "Released": "Vydáno", "Returning Series": "Pokračuje", "Ended": "Ukončeno", "Canceled": "Zrušeno",
        "In Production": "Ve výrobě", "Post Production": "Postprodukce", "Planned": "Plánováno",
        "Rumored": "Neoficiální", "Pilot": "Pilot",
    ]
}

struct TMDBPerson: Identifiable, Hashable {
    let id: Int
    let name: String
    let role: String?
    let photo: URL?
    /// Profese podle TMDB („Acting“, „Directing“…); herci jsou „Acting“.
    var department = "Acting"
    /// Lze otevřít stránku osoby (TMDB ID). Lidé z doplňku bez ID ne.
    var linked = true
    /// Jedinečné v rámci řady (stejný člověk může být v obsazení i ve štábu).
    var rowID: String { "\(department)|\(id)|\(name)|\(role ?? "")" }

    /// Pořadí profesí ve výběru.
    static let departmentOrder = ["Acting", "Directing", "Writing", "Production", "Camera", "Editing", "Sound",
                                  "Art", "Costume & Make-Up", "Visual Effects", "Lighting", "Crew"]

    /// Název profese ve výběru nad řadou lidí.
    static func departmentTitle(_ value: String) -> String {
        value == "Acting" ? "Obsazení" : department(value)
    }

    static func department(_ value: String) -> String {
        [
            "Acting": "Herectví", "Directing": "Režie", "Writing": "Scénář", "Production": "Produkce",
            "Sound": "Zvuk", "Camera": "Kamera", "Editing": "Střih", "Art": "Výprava",
            "Costume & Make-Up": "Kostýmy a masky", "Visual Effects": "Vizuální efekty", "Crew": "Štáb",
            "Lighting": "Osvětlení", "Voice": "Dabing",
        ][value] ?? value
    }
}

struct TMDBVideo: Identifiable, Hashable {
    let key: String
    let name: String
    /// Druh videa sjednocený z TMDB i SCC (Trailer, Teaser, Clip, Behind the Scenes, Featurette…).
    var type = "Trailer"
    var id: String { key }

    static let typeOrder = ["Trailer", "Teaser", "Clip", "Behind the Scenes", "Featurette", "Bloopers", "Opening Credits"]

    /// „trailer“, „behind_the_scenes“ apod. → podoba z TMDB.
    static func normalized(_ raw: String?) -> String {
        let value = (raw ?? "").lowercased().replacingOccurrences(of: "_", with: " ").trimmingCharacters(in: .whitespaces)
        switch value {
        case "", "trailer", "trailers": return "Trailer"
        case "teaser", "teasers": return "Teaser"
        case "clip", "clips": return "Clip"
        case "behind the scenes", "bts", "making of": return "Behind the Scenes"
        case "featurette", "featurettes": return "Featurette"
        case "bloopers", "blooper": return "Bloopers"
        case "opening credits": return "Opening Credits"
        default: return value.prefix(1).uppercased() + value.dropFirst()
        }
    }

    /// Název druhu ve výběru.
    static func typeTitle(_ type: String) -> String {
        ["Trailer": "Trailery", "Teaser": "Teasery", "Clip": "Klipy", "Behind the Scenes": "Ze zákulisí",
         "Featurette": "Featurety", "Bloopers": "Natáčecí chyby", "Opening Credits": "Úvodní titulky"][type] ?? type
    }
    var thumbnail: URL? { URL(string: "https://img.youtube.com/vi/\(key)/hqdefault.jpg") }
    var url: URL? { URL(string: "https://www.youtube.com/watch?v=\(key)") }
}

struct TMDBReview: Identifiable, Hashable {
    let id: String
    let author: String
    let content: String
    let date: Date?
}

struct TMDBProvider: Identifiable, Hashable {
    let id: String
    let name: String
    let logo: URL?
    let kind: String
}

struct TMDBProviders {
    let link: URL?
    let entries: [TMDBProvider]
}

struct TMDBEpisode {
    let name: String?
    let overview: String?
    let still: URL?
    var airDate: Date?
    var runtime: Int?
}

struct TMDBError: LocalizedError {
    let status: Int
    var errorDescription: String? {
        status == 401 ? "Neplatný API klíč." : "Server odpověděl chybou HTTP \(status)."
    }
}

struct TMDBClient {
    /// API klíč (v3) nebo přístupový token (v4, začíná „eyJ“).
    let credential: String
    var language = Locale.preferredLanguages.first ?? "cs-CZ"

    private func get<T: Decodable>(_ path: String, _ query: [String: String] = [:]) async throws -> T {
        var components = URLComponents(string: "https://api.themoviedb.org/3/" + path)!
        var items = query.map { URLQueryItem(name: $0.key, value: $0.value) }
        items.append(URLQueryItem(name: "language", value: language))
        let isToken = credential.hasPrefix("eyJ")
        if !isToken { items.append(URLQueryItem(name: "api_key", value: credential)) }
        components.queryItems = items
        var request = URLRequest(url: components.url!, timeoutInterval: 20)
        if isToken { request.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization") }
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw TMDBError(status: status) }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(T.self, from: data)
    }

    func validate() async throws {
        struct Reply: Decodable {}
        let _: Reply = try await get("configuration")
    }

    private static func image(_ path: String?, _ size: String) -> URL? {
        path.flatMap { URL(string: "https://image.tmdb.org/t/p/\(size)\($0)") }
    }

    private static func text(_ value: String?) -> String? {
        value.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// IMDb ID kdekoli v řetězci, např. `scc:<oid>:tt0133093` → `tt0133093`.
    static func imdbID(in text: String) -> String? {
        text.firstMatch(of: /tt\d{5,}/).map { String($0.output) } ?? IMDbRegistry.lookup(text)
    }

    /// TMDB ID titulu podle `tmdb:123`, IMDb ID obsaženého v ID, nebo nakonec podle názvu a roku.
    func resolve(id: String, type: String, name: String? = nil, year: String? = nil) async throws -> Int? {
        guard type == "movie" || type == "series" else { return nil }
        let isSeries = type == "series"
        if id.hasPrefix("tmdb:"), let number = id.split(separator: ":").dropFirst().first.flatMap({ Int($0) }) {
            return number
        } else if let imdb = Self.imdbID(in: id) {
            struct Found: Decodable {
                struct Match: Decodable { let id: Int }
                let movieResults: [Match]
                let tvResults: [Match]
            }
            let found: Found = try await get("find/\(imdb)", ["external_source": "imdb_id"])
            return (isSeries ? found.tvResults : found.movieResults).first?.id
        } else if let name, !name.isEmpty, let match = try await searchTitles(name, series: isSeries, year: year).first,
                  let number = Int(match.id.dropFirst("tmdb:".count)) {
            return number
        }
        return nil
    }

    /// Postavy a rod herců (offline překlad podle nich pozná rod oslovených a mluvčích).
    /// U seriálu postavy ze všech řad.
    func characters(id: String, type: String, name: String? = nil, year: String? = nil) async throws
        -> [(name: String, gender: Gender)] {
        guard let tmdbID = try await resolve(id: id, type: type, name: name, year: year) else { return [] }
        // TMDB: 1 = žena, 2 = muž, 0 a 3 = neuvedeno / nebinární.
        func gender(_ value: Int?) -> Gender? { value == 1 ? .female : (value == 2 ? .male : nil) }
        if type == "series" {
            struct Reply: Decodable {
                struct Cast: Decodable {
                    struct Role: Decodable { let character: String? }
                    let gender: Int?
                    let roles: [Role]?
                }
                let cast: [Cast]
            }
            let reply: Reply = try await get("tv/\(tmdbID)/aggregate_credits")
            return reply.cast.flatMap { member -> [(name: String, gender: Gender)] in
                guard let gender = gender(member.gender) else { return [] }
                return (member.roles ?? []).compactMap { role -> (name: String, gender: Gender)? in
                    guard let character = role.character, !character.isEmpty else { return nil }
                    return (name: character, gender: gender)
                }
            }
        }
        struct Reply: Decodable {
            struct Cast: Decodable {
                let character: String?
                let gender: Int?
            }
            let cast: [Cast]
        }
        let reply: Reply = try await get("movie/\(tmdbID)/credits")
        return reply.cast.compactMap { member -> (name: String, gender: Gender)? in
            guard let gender = gender(member.gender), let character = member.character, !character.isEmpty else { return nil }
            return (name: character, gender: gender)
        }
    }

    /// Najde titul podle `tmdb:123`, IMDb ID obsaženého v ID, nebo nakonec podle názvu a roku.
    func info(id: String, type: String, name: String? = nil, year: String? = nil) async throws -> TMDBInfo? {
        guard let tmdbID = try await resolve(id: id, type: type, name: name, year: year) else { return nil }
        let isSeries = type == "series"

        struct Details: Decodable {
            struct Genre: Decodable { let name: String }
            struct Credits: Decodable {
                struct Cast: Decodable {
                    let id: Int
                    let name: String
                    let character: String?
                    let profilePath: String?
                }
                struct Crew: Decodable {
                    let id: Int
                    let name: String
                    let job: String?
                    let department: String?
                    let profilePath: String?
                }
                let cast: [Cast]
                let crew: [Crew]?
            }
            let title: String?
            let name: String?
            let overview: String?
            let releaseDate: String?
            let firstAirDate: String?
            let voteAverage: Double?
            let genres: [Genre]?
            let backdropPath: String?
            let credits: Credits?
            let runtime: Int?
            let episodeRunTime: [Int]?
            let status: String?
            let productionCountries: [Named]?
            let productionCompanies: [Named]?
            let budget: Int64?
            let revenue: Int64?
            let images: Images?
            let imdbId: String?
            let voteCount: Int?
            let belongsToCollection: Collection?
            struct Collection: Decodable { let id: Int }
            let releaseDates: ReleaseDates?
            let contentRatings: ContentRatings?
            let externalIds: External?
            let videos: VideoList?
            let recommendations: RelatedList?
            let reviews: ReviewList?

            struct External: Decodable { let imdbId: String? }
            struct ReleaseDates: Decodable {
                struct Country: Decodable {
                    struct Release: Decodable { let certification: String? }
                    let iso31661: String
                    let releaseDates: [Release]
                }
                let results: [Country]
            }
            struct ContentRatings: Decodable {
                struct Country: Decodable {
                    let iso31661: String
                    let rating: String?
                }
                let results: [Country]
            }
            struct Video: Decodable {
                let key: String
                let name: String
                let site: String
                let type: String
            }
            struct VideoList: Decodable { let results: [Video] }
            struct Related: Decodable {
                let id: Int
                let title: String?
                let name: String?
                let posterPath: String?
                let releaseDate: String?
                let firstAirDate: String?
            }
            struct RelatedList: Decodable { let results: [Related] }
            struct Review: Decodable {
                let id: String
                let author: String
                let content: String
                let createdAt: String?
            }
            struct ReviewList: Decodable { let results: [Review] }
            struct Named: Decodable { let name: String }
            struct Picture: Decodable {
                let filePath: String
                let iso6391: String?
            }
            struct Images: Decodable {
                let logos: [Picture]?
                let posters: [Picture]?
            }
        }
        let code = String(language.prefix(2))
        let details: Details = try await get("\(isSeries ? "tv" : "movie")/\(tmdbID)",
                                             ["append_to_response": "credits,images,videos,recommendations,reviews,external_ids,"
                                                + (isSeries ? "content_ratings" : "release_dates"),
                                              "include_image_language": "\(code),en,null",
                                              "include_video_language": "\(code),en"])
        /// SVG obrázky AsyncImage neumí zobrazit.
        func pick(_ list: [Details.Picture]?, _ languages: [String?]) -> String? {
            let usable = (list ?? []).filter { !$0.filePath.hasSuffix(".svg") }
            for language in languages {
                if let match = usable.first(where: { $0.iso6391 == language }) { return match.filePath }
            }
            return nil
        }
        var seen = Set<Int>()
        let cast = (details.credits?.cast ?? []).filter { seen.insert($0.id).inserted }.prefix(20).map {
            TMDBPerson(id: $0.id, name: $0.name, role: Self.text($0.character),
                       photo: Self.image($0.profilePath, "w185"))
        }
        // Všechna videa s druhem; výběr druhu je v detailu.
        let trailers = (details.videos?.results ?? []).filter { $0.site == "YouTube" }
            .map { TMDBVideo(key: $0.key, name: $0.name, type: TMDBVideo.normalized($0.type)) }
            .sorted { (TMDBVideo.typeOrder.firstIndex(of: $0.type) ?? 99) < (TMDBVideo.typeOrder.firstIndex(of: $1.type) ?? 99) }
            .prefix(40)
        var crewSeen = Set<String>()
        let crew = (details.credits?.crew ?? []).filter { crewSeen.insert("\($0.department ?? "")|\($0.id)").inserted }
            .prefix(80).map {
                TMDBPerson(id: $0.id, name: $0.name, role: Self.text($0.job), photo: Self.image($0.profilePath, "w185"),
                           department: $0.department ?? "Crew")
            }
        let related = (details.recommendations?.results ?? []).prefix(20).compactMap { item -> MetaPreview? in
            guard let name = item.title ?? item.name else { return nil }
            return MetaPreview(id: "tmdb:\(item.id)", type: type, name: name,
                               poster: Self.image(item.posterPath, "w342")?.absoluteString,
                               releaseInfo: Self.text(item.releaseDate ?? item.firstAirDate).map { String($0.prefix(4)) })
        }
        let reviews = (details.reviews?.results ?? []).prefix(10).map {
            TMDBReview(id: $0.id, author: $0.author, content: $0.content,
                       date: $0.createdAt.flatMap { try? Date($0, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)) })
        }
        var result = TMDBInfo(id: tmdbID, isSeries: isSeries,
                        title: Self.text(details.title ?? details.name),
                        overview: Self.text(details.overview),
                        year: Self.text(details.releaseDate ?? details.firstAirDate).map { String($0.prefix(4)) },
                        rating: details.voteAverage.flatMap { $0 > 0 ? $0 : nil },
                        genres: details.genres?.map(\.name) ?? [],
                        backdrop: Self.image(details.backdropPath, "w1280"),
                        logo: Self.image(pick(details.images?.logos, [code, "en", nil]), "w500"),
                        textlessPoster: Self.image(pick(details.images?.posters, [nil, "xx"]), "w780"),
                        runtime: details.runtime ?? details.episodeRunTime?.first,
                        status: Self.text(details.status),
                        countries: details.productionCountries?.map(\.name) ?? [],
                        companies: details.productionCompanies?.map(\.name) ?? [],
                        budget: details.budget,
                        revenue: details.revenue,
                        cast: Array(cast))
        result.imdbID = Self.text(details.imdbId ?? details.externalIds?.imdbId)
        result.votes = details.voteCount.flatMap { $0 > 0 ? $0 : nil }
        result.collectionID = details.belongsToCollection?.id
        let region = Locale.current.region?.identifier ?? "CZ"
        func certification(_ code: String) -> String? {
            let movie = details.releaseDates?.results.first { $0.iso31661 == code }?
                .releaseDates.compactMap { Self.text($0.certification) }.first
            let show = details.contentRatings?.results.first { $0.iso31661 == code }?.rating
            return movie ?? Self.text(show)
        }
        result.certification = certification(region) ?? certification("US")
        result.trailers = Array(trailers)
        result.crew = Array(crew)
        result.related = related
        result.reviews = Array(reviews)
        return result
    }

    /// Filmy nebo seriály podle názvu; ID mají tvar `tmdb:123`.
    func searchTitles(_ query: String, series: Bool, year: String? = nil) async throws -> [MetaPreview] {
        struct Reply: Decodable {
            struct Item: Decodable {
                let id: Int
                let title: String?
                let name: String?
                let posterPath: String?
                let backdropPath: String?
                let releaseDate: String?
                let firstAirDate: String?
            }
            let results: [Item]
        }
        var query = ["query": query]
        if let year, year.count == 4 { query[series ? "first_air_date_year" : "year"] = year }
        let reply: Reply = try await get("search/\(series ? "tv" : "movie")", query)
        return reply.results.compactMap { item in
            guard let name = item.title ?? item.name else { return nil }
            return MetaPreview(id: "tmdb:\(item.id)", type: series ? "series" : "movie", name: name,
                               poster: Self.image(item.posterPath, "w342")?.absoluteString,
                               background: Self.image(item.backdropPath, "w780")?.absoluteString,
                               releaseInfo: Self.text(item.releaseDate ?? item.firstAirDate).map { String($0.prefix(4)) })
        }
    }

    func searchPeople(_ query: String) async throws -> [TMDBPerson] {
        struct Reply: Decodable {
            struct Item: Decodable {
                let id: Int
                let name: String
                let knownForDepartment: String?
                let profilePath: String?
            }
            let results: [Item]
        }
        let reply: Reply = try await get("search/person", ["query": query])
        return reply.results.map {
            TMDBPerson(id: $0.id, name: $0.name, role: $0.knownForDepartment.map(TMDBPerson.department),
                       photo: Self.image($0.profilePath, "w342"))
        }
    }

    struct Credit: Identifiable, Hashable {
        let preview: MetaPreview
        let backdrop: URL?
        let year: Int?
        let role: String?
        let department: String
        let episodes: Int?
        let rating: Double?
        let votes: Int?
        var id: String { "\(preview.type)|\(preview.id)|\(department)|\(role ?? "")" }
    }

    struct PersonDetails {
        let department: String?
        let biography: String?
        let birthday: Date?
        let deathday: Date?
        let place: String?
        let aliases: [String]
        let imdbID: String?
        let photos: [URL]
        let credits: [Credit]

        /// Nejznámější role: nejvíc hodnocené tituly s obrázkem na šířku.
        var knownFor: [Credit] {
            var seen = Set<String>()
            return credits.filter { $0.backdrop != nil && seen.insert($0.preview.id).inserted }
                .sorted { ($0.votes ?? 0) > ($1.votes ?? 0) }
                .prefix(10).map { $0 }
        }
    }

    func person(_ id: Int) async throws -> PersonDetails {
        struct Reply: Decodable {
            struct Credit: Decodable {
                let id: Int
                let mediaType: String?
                let title: String?
                let name: String?
                let posterPath: String?
                let backdropPath: String?
                let releaseDate: String?
                let firstAirDate: String?
                let voteAverage: Double?
                let voteCount: Int?
                let character: String?
                let job: String?
                let department: String?
                let episodeCount: Int?
            }
            struct Credits: Decodable {
                let cast: [Credit]
                let crew: [Credit]
            }
            struct Images: Decodable {
                struct Profile: Decodable { let filePath: String }
                let profiles: [Profile]
            }
            struct External: Decodable { let imdbId: String? }
            let knownForDepartment: String?
            let biography: String?
            let birthday: String?
            let deathday: String?
            let placeOfBirth: String?
            let alsoKnownAs: [String]?
            let imdbId: String?
            let images: Images?
            let combinedCredits: Credits?
        }
        // Životopis česky, a když chybí, anglicky.
        let reply: Reply = try await get("person/\(id)", ["append_to_response": "combined_credits,images"])
        var biography = Self.text(reply.biography)
        if biography == nil, !language.hasPrefix("en") {
            struct Bio: Decodable { let biography: String? }
            var english = self
            english.language = "en-US"
            biography = Self.text((try? await english.get("person/\(id)") as Bio)?.biography)
        }
        func date(_ text: String?) -> Date? { text.flatMap { try? Date($0, strategy: .iso8601.year().month().day()) } }
        func credit(_ item: Reply.Credit, cast: Bool) -> Credit? {
            guard let name = item.title ?? item.name, let media = item.mediaType, media == "movie" || media == "tv" else { return nil }
            let date = Self.text(item.releaseDate ?? item.firstAirDate)
            // Jen tituly, které už vyšly (bez data jsou ohlášené, ne vydané).
            guard let date, date.count >= 10, date.prefix(10) <= Self.today else { return nil }
            let preview = MetaPreview(id: "tmdb:\(item.id)", type: media == "tv" ? "series" : "movie", name: name,
                                      poster: Self.image(item.posterPath, "w342")?.absoluteString,
                                      background: Self.image(item.backdropPath, "w780")?.absoluteString,
                                      releaseInfo: String(date.prefix(4)))
            let character = Self.text(item.character)
            let department = cast
                ? ((character?.localizedCaseInsensitiveContains("voice") ?? false) ? "Voice" : "Acting")
                : (item.department ?? "Crew")
            return Credit(preview: preview, backdrop: Self.image(item.backdropPath, "w780"),
                          year: Int(date.prefix(4)), role: cast ? character : Self.text(item.job),
                          department: department, episodes: item.episodeCount,
                          rating: item.voteAverage, votes: item.voteCount)
        }
        let credits = (reply.combinedCredits?.cast ?? []).compactMap { credit($0, cast: true) }
            + (reply.combinedCredits?.crew ?? []).compactMap { credit($0, cast: false) }
        return PersonDetails(department: reply.knownForDepartment.map(TMDBPerson.department),
                             biography: biography, birthday: date(reply.birthday), deathday: date(reply.deathday),
                             place: Self.text(reply.placeOfBirth),
                             aliases: Array((reply.alsoKnownAs ?? []).prefix(4)),
                             imdbID: Self.text(reply.imdbId),
                             photos: (reply.images?.profiles ?? []).prefix(12).compactMap { Self.image($0.filePath, "w500") },
                             credits: credits)
    }

    /// Dnešní datum ve tvaru YYYY-MM-DD (TMDB data se porovnávají jako text).
    private static var today: String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: .now)
    }

    /// Kde titul legálně sledovat (data JustWatch přes TMDB) pro region zařízení.
    func providers(_ id: Int, series: Bool) async throws -> TMDBProviders? {
        struct Reply: Decodable {
            struct Entry: Decodable {
                let providerId: Int
                let providerName: String
                let logoPath: String?
            }
            struct Region: Decodable {
                let link: String?
                let flatrate: [Entry]?
                let free: [Entry]?
                let ads: [Entry]?
                let rent: [Entry]?
                let buy: [Entry]?
            }
            let results: [String: Region]
        }
        let reply: Reply = try await get("\(series ? "tv" : "movie")/\(id)/watch/providers")
        let code = Locale.current.region?.identifier ?? "CZ"
        guard let region = reply.results[code] else { return nil }
        var seen = Set<Int>()
        var entries: [TMDBProvider] = []
        for (list, kind) in [(region.flatrate, "Předplatné"), (region.free, "Zdarma"), (region.ads, "S reklamami"),
                             (region.rent, "Půjčení"), (region.buy, "Koupě")] {
            for entry in list ?? [] where seen.insert(entry.providerId).inserted {
                entries.append(TMDBProvider(id: "\(entry.providerId)", name: entry.providerName,
                                            logo: Self.image(entry.logoPath, "w154"), kind: kind))
            }
        }
        return entries.isEmpty ? nil : TMDBProviders(link: region.link.flatMap(URL.init(string:)), entries: entries)
    }

    /// Epizody jedné řady podle čísla dílu.
    func season(_ show: Int, _ number: Int) async throws -> [Int: TMDBEpisode] {
        struct Season: Decodable {
            struct Episode: Decodable {
                let episodeNumber: Int
                let name: String?
                let overview: String?
                let stillPath: String?
                let airDate: String?
                let runtime: Int?
            }
            let episodes: [Episode]
        }
        let season: Season = try await get("tv/\(show)/season/\(number)")
        return Dictionary(season.episodes.map {
            ($0.episodeNumber, TMDBEpisode(name: Self.text($0.name), overview: Self.text($0.overview),
                                           still: Self.image($0.stillPath, "w500"),
                                           airDate: $0.airDate.flatMap { try? Date($0, strategy: .iso8601.year().month().day()) },
                                           runtime: $0.runtime))
        }, uniquingKeysWith: { first, _ in first })
    }

    /// Filmy ze stejné kolekce (např. všechny díly Matrixu), seřazené podle data.
    func collection(_ id: Int) async throws -> (name: String, parts: [MetaPreview]) {
        struct Reply: Decodable {
            struct Part: Decodable {
                let id: Int
                let title: String?
                let posterPath: String?
                let releaseDate: String?
            }
            let name: String
            let parts: [Part]
        }
        let reply: Reply = try await get("collection/\(id)")
        let parts = reply.parts.sorted { ($0.releaseDate ?? "9999") < ($1.releaseDate ?? "9999") }.compactMap { part -> MetaPreview? in
            guard let title = part.title else { return nil }
            return MetaPreview(id: "tmdb:\(part.id)", type: "movie", name: title,
                               poster: Self.image(part.posterPath, "w342")?.absoluteString,
                               releaseInfo: Self.text(part.releaseDate).map { String($0.prefix(4)) })
        }
        return (reply.name, parts)
    }
}

@MainActor
@Observable
final class TMDBSettings {
    private static let key = "tmdbCredential"
    private(set) var credential: String = Keychain.read(TMDBSettings.key)
        .flatMap { String(data: $0, encoding: .utf8) } ?? ""

    var client: TMDBClient? { credential.isEmpty ? nil : TMDBClient(credential: credential) }

    /// Ověří klíč a uloží ho. Vrací false, pokud se nepodařilo zapsat do Keychainu.
    func save(_ value: String) async throws -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        try await TMDBClient(credential: trimmed).validate()
        credential = trimmed
        return Keychain.write(Data(trimmed.utf8), for: Self.key)
    }

    func remove() {
        credential = ""
        Keychain.delete(Self.key)
    }
}
