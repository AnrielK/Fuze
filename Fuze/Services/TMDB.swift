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
    let cast: [TMDBPerson]
}

struct TMDBPerson: Identifiable {
    let id: Int
    let name: String
    let role: String?
    let photo: URL?
}

struct TMDBEpisode {
    let name: String?
    let overview: String?
    let still: URL?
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

    /// Umí ID ve tvaru `tt…` (IMDb) a `tmdb:123`; ostatní vrací nil.
    func info(id: String, type: String) async throws -> TMDBInfo? {
        guard type == "movie" || type == "series" else { return nil }
        let isSeries = type == "series"
        let tmdbID: Int
        if id.hasPrefix("tmdb:"), let number = id.split(separator: ":").dropFirst().first.flatMap({ Int($0) }) {
            tmdbID = number
        } else if id.hasPrefix("tt"), id.dropFirst(2).allSatisfy(\.isNumber) {
            struct Found: Decodable {
                struct Match: Decodable { let id: Int }
                let movieResults: [Match]
                let tvResults: [Match]
            }
            let found: Found = try await get("find/\(id)", ["external_source": "imdb_id"])
            guard let match = (isSeries ? found.tvResults : found.movieResults).first else { return nil }
            tmdbID = match.id
        } else {
            return nil
        }

        struct Details: Decodable {
            struct Genre: Decodable { let name: String }
            struct Credits: Decodable {
                struct Cast: Decodable {
                    let id: Int
                    let name: String
                    let character: String?
                    let profilePath: String?
                }
                let cast: [Cast]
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
        }
        let details: Details = try await get("\(isSeries ? "tv" : "movie")/\(tmdbID)", ["append_to_response": "credits"])
        var seen = Set<Int>()
        let cast = (details.credits?.cast ?? []).filter { seen.insert($0.id).inserted }.prefix(20).map {
            TMDBPerson(id: $0.id, name: $0.name, role: Self.text($0.character),
                       photo: Self.image($0.profilePath, "w185"))
        }
        return TMDBInfo(id: tmdbID, isSeries: isSeries,
                        title: Self.text(details.title ?? details.name),
                        overview: Self.text(details.overview),
                        year: Self.text(details.releaseDate ?? details.firstAirDate).map { String($0.prefix(4)) },
                        rating: details.voteAverage.flatMap { $0 > 0 ? $0 : nil },
                        genres: details.genres?.map(\.name) ?? [],
                        backdrop: Self.image(details.backdropPath, "w1280"),
                        cast: Array(cast))
    }

    /// Epizody jedné řady podle čísla dílu.
    func season(_ show: Int, _ number: Int) async throws -> [Int: TMDBEpisode] {
        struct Season: Decodable {
            struct Episode: Decodable {
                let episodeNumber: Int
                let name: String?
                let overview: String?
                let stillPath: String?
            }
            let episodes: [Episode]
        }
        let season: Season = try await get("tv/\(show)/season/\(number)")
        return Dictionary(season.episodes.map {
            ($0.episodeNumber, TMDBEpisode(name: Self.text($0.name), overview: Self.text($0.overview),
                                           still: Self.image($0.stillPath, "w300")))
        }, uniquingKeysWith: { first, _ in first })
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
