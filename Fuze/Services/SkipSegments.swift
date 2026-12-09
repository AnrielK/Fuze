import Foundation

/// Úsek videa, který jde přeskočit (úvod, shrnutí, upoutávka) nebo po kterém
/// začínají závěrečné titulky (další díl).
struct SkipSegment: Equatable, Sendable {
    enum Kind: String, Sendable { case intro, recap, credits, preview }
    enum Source: String, Sendable { case chapters, scc, theIntroDB, introDB, subtitles, vision, sccSeries, learned }

    let kind: Kind
    let start: Double
    /// Nil = do konce videa.
    let end: Double?
    let source: Source

    /// Text tlačítka v přehrávači.
    var skipTitle: String {
        switch kind {
        case .intro: "Přeskočit úvod"
        case .recap: "Přeskočit shrnutí"
        case .preview: "Přeskočit upoutávku"
        case .credits: "Přeskočit titulky"
        }
    }

    /// Jen odhad z ostatních dílů (naučený v zařízení nebo ze serveru), ne čas tohoto dílu.
    var isEstimate: Bool { source == .learned || source == .sccSeries }

    /// Čas tohoto dílu zjištěný v zařízení (i z databází) – pošle se na server pro ostatní.
    var isShareable: Bool { ![.scc, .sccSeries, .learned].contains(source) }

    func contains(_ time: Double, duration: Double) -> Bool {
        time >= start && time < (end ?? duration) - 1
    }
}

/// Hledání úseků: kapitoly v souboru → komunitní databáze (TheIntroDB, IntroDB) →
/// konec dialogů v titulcích. Každý zdroj doplní jen to, co předchozí nenašly.
enum SkipSegments {
    // MARK: Kapitoly

    /// Úseky z pojmenovaných kapitol souboru („Intro“, „Opening“, „Credits“…).
    static func fromChapters(_ chapters: [(title: String, time: Double)], duration: Double) -> [SkipSegment] {
        guard duration > 0, !chapters.isEmpty else { return [] }
        let sorted = chapters.sorted { $0.time < $1.time }
        var result: [SkipSegment] = []
        for (index, chapter) in sorted.enumerated() {
            guard let kind = kind(ofChapter: chapter.title) else { continue }
            let end = index + 1 < sorted.count ? sorted[index + 1].time : nil
            // Titulky do konce; úvod a shrnutí musí mít konec (jinak nevíme, kam skočit).
            if kind != .credits && end == nil { continue }
            if let end, end <= chapter.time { continue }
            // Úvod delší než 5 minut nebude úvod, ale špatně pojmenovaná kapitola.
            if kind != .credits, let end, end - chapter.time > 300 { continue }
            result.append(SkipSegment(kind: kind, start: chapter.time, end: end, source: .chapters))
        }
        return result
    }

    private static func kind(ofChapter title: String) -> SkipSegment.Kind? {
        let t = title.lowercased().trimmingCharacters(in: .whitespaces)
        func has(_ words: [String]) -> Bool {
            words.contains { word in
                t == word || t.hasPrefix(word + " ") || t.hasSuffix(" " + word) || t.contains(" " + word + " ")
            }
        }
        if has(["recap", "previously", "shrnutí", "minule"]) { return .recap }
        // „Opening credits“ je úvod, proto se úvod zkouší před titulky.
        if has(["intro", "opening", "op", "úvod", "znělka"]) { return .intro }
        if has(["preview", "next time", "next episode", "upoutávka"]) { return .preview }
        if has(["credits", "ending", "ed", "outro", "titulky", "end", "end titles"]) { return .credits }
        return nil
    }

    // MARK: Titulky

    /// Začátek závěrečných titulků podle konce posledního dialogu v souboru titulků.
    /// Řádky s podpisem překladatele / webu se nepočítají.
    static func creditsFromSubtitles(_ cues: [SubtitleCue], duration: Double) -> SkipSegment? {
        guard duration > 300 else { return nil }
        let signature = /(?i)(titulky|přelo|preklad|překlad|translat|subtit|sync|opensubtitles|addic7ed|www\.|\.com|\.cz|\.org|ripped|encoded)/
        let dialogue = cues.filter { $0.text.firstMatch(of: signature) == nil && $0.end < duration }
        guard let last = dialogue.max(by: { $0.end < $1.end }) else { return nil }
        let gap = duration - last.end
        // Titulky obvykle trvají 20 s až pár minut; delší mezera = titulky nepokrývají konec.
        guard gap >= 20, gap <= min(600, duration * 0.15) else { return nil }
        return SkipSegment(kind: .credits, start: last.end + 2, end: nil, source: .subtitles)
    }

    // MARK: Databáze

    /// TheIntroDB (podle TMDB/IMDb id) a pak IntroDB.app (IMDb id). Výsledek se drží v paměti.
    static func fromDatabases(imdb: String?, tmdb: Int?, season: Int?, episode: Int?,
                              isMovie: Bool, duration: Double) async -> [SkipSegment] {
        guard imdb != nil || tmdb != nil else { return [] }
        let key = "\(imdb ?? "")|\(tmdb ?? 0)|\(season ?? -1)|\(episode ?? -1)"
        if let cached = await Cache.shared.get(key) { return cached }
        // Obě databáze najednou; IntroDB doplní, co TheIntroDB nemá (často titulky).
        async let first = try? theIntroDB(imdb: imdb, tmdb: tmdb, season: season, episode: episode,
                                          isMovie: isMovie, duration: duration)
        async let second: [SkipSegment]? = imdb == nil ? nil
            : try? introDB(imdb: imdb!, season: season, episode: episode, isMovie: isMovie)
        var segments = merge([await first ?? [], await second ?? []])
        // Časy, které se do tohoto videa nevejdou (jiná verze), se zahodí.
        // Úvod, shrnutí a upoutávka bez konce nedávají smysl (nevíme, kam skočit).
        segments = segments.filter {
            $0.start < duration && ($0.end ?? duration) <= duration + 5 && ($0.kind == .credits || $0.end != nil)
        }
        await Cache.shared.set(key, segments)
        return segments
    }

    private actor Cache {
        static let shared = Cache()
        private var values: [String: [SkipSegment]] = [:]
        func get(_ key: String) -> [SkipSegment]? { values[key] }
        func set(_ key: String, _ value: [SkipSegment]) { values[key] = value }
    }

    private static func get(_ url: URL) async throws -> Data {
        var request = URLRequest(url: url, timeoutInterval: 8)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { throw URLError(.badServerResponse) }
        return data
    }

    /// https://api.theintrodb.org/v4/media – pole úseků {start_ms, end_ms} v ms, null = začátek/konec.
    private static func theIntroDB(imdb: String?, tmdb: Int?, season: Int?, episode: Int?,
                                   isMovie: Bool, duration: Double) async throws -> [SkipSegment] {
        var components = URLComponents(string: "https://api.theintrodb.org/v4/media")!
        var query: [URLQueryItem] = []
        if let tmdb { query.append(.init(name: "tmdb_id", value: String(tmdb))) }
        if let imdb { query.append(.init(name: "imdb_id", value: imdb)) }
        if !isMovie, let season, let episode {
            query.append(.init(name: "season", value: String(season)))
            query.append(.init(name: "episode", value: String(episode)))
        }
        if duration > 0 { query.append(.init(name: "duration_ms", value: String(Int(duration * 1000)))) }
        components.queryItems = query
        struct Raw: Decodable { let start_ms: Double?; let end_ms: Double? }
        struct Response: Decodable { let intro, recap, credits, preview: [Raw]? }
        let response = try JSONDecoder().decode(Response.self, from: try await get(components.url!))
        func map(_ list: [Raw]?, _ kind: SkipSegment.Kind) -> [SkipSegment] {
            (list ?? []).map {
                SkipSegment(kind: kind, start: ($0.start_ms ?? 0) / 1000, end: $0.end_ms.map { $0 / 1000 }, source: .theIntroDB)
            }
        }
        return map(response.recap, .recap) + map(response.intro, .intro)
            + map(response.credits, .credits) + map(response.preview, .preview)
    }

    /// https://api.introdb.app/segments – objekty intro/recap/outro se start_ms/end_ms.
    private static func introDB(imdb: String, season: Int?, episode: Int?, isMovie: Bool) async throws -> [SkipSegment] {
        var components = URLComponents(string: "https://api.introdb.app/segments")!
        var query = [URLQueryItem(name: "imdb_id", value: imdb)]
        if !isMovie, let season, let episode {
            query += [.init(name: "season", value: String(season)), .init(name: "episode", value: String(episode))]
        } else {
            query.append(.init(name: "is_movie", value: "true"))
        }
        components.queryItems = query
        struct Raw: Decodable { let start_ms: Double?; let end_ms: Double? }
        struct Response: Decodable { let intro, recap, outro: Raw? }
        let response = try JSONDecoder().decode(Response.self, from: try await get(components.url!))
        func map(_ raw: Raw?, _ kind: SkipSegment.Kind) -> SkipSegment? {
            guard let raw, raw.start_ms != nil || raw.end_ms != nil else { return nil }
            return SkipSegment(kind: kind, start: (raw.start_ms ?? 0) / 1000, end: raw.end_ms.map { $0 / 1000 }, source: .introDB)
        }
        return [map(response.recap, .recap), map(response.intro, .intro), map(response.outro, .credits)].compactMap { $0 }
    }

    // MARK: Stream Cinema (sdílené mezi zařízeními)

    /// Základ adresy Stream Cinema (`…/stremio/<klíč>`) z adresy doplňku, nebo nil.
    static func sccBase(from addonBase: String) -> String? {
        guard let match = addonBase.firstMatch(of: /^(https?:\/\/[^\/]+\/stremio\/[^\/]+)/) else { return nil }
        return String(match.1)
    }

    private static func sccURL(base: String, id: String) -> URL? {
        let escaped = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))) ?? id
        return URL(string: "\(base)/skip/\(escaped).json")
    }

    /// Časy tohoto dílu nahlášené z ostatních zařízení (a odhad titulků z ostatních dílů seriálu).
    static func fromSCC(base: String, id: String, duration: Double) async -> [SkipSegment] {
        guard var components = sccURL(base: base, id: id).flatMap({ URLComponents(url: $0, resolvingAgainstBaseURL: false) })
        else { return [] }
        components.queryItems = [URLQueryItem(name: "duration", value: String(Int(duration)))]
        struct Raw: Decodable { let kind: String; let start: Double; let end: Double?; let source: String? }
        struct Response: Decodable { let segments: [Raw] }
        guard let url = components.url, let data = try? await get(url),
              let response = try? JSONDecoder().decode(Response.self, from: data) else { return [] }
        return response.segments.compactMap { raw in
            guard let kind = SkipSegment.Kind(rawValue: raw.kind) else { return nil }
            return SkipSegment(kind: kind, start: raw.start, end: raw.end, source: raw.source == "series" ? .sccSeries : .scc)
        }
    }

    /// Pošle zjištěný úsek na server; vrátí HTTP stav (0 = bez odpovědi) pro diagnostiku.
    @discardableResult
    static func report(_ segment: SkipSegment, base: String, id: String, duration: Double) async -> Int {
        guard let url = sccURL(base: base, id: id) else { return 0 }
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body: [String: Any] = ["kind": segment.kind.rawValue, "start": segment.start,
                                   "duration": duration, "source": segment.source.rawValue]
        if let end = segment.end { body["end"] = end }
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        guard let (_, response) = try? await URLSession.shared.data(for: request) else { return 0 }
        return (response as? HTTPURLResponse)?.statusCode ?? 0
    }

    // MARK: Naučené u seriálu

    /// Kolik sekund před koncem začínají titulky u dílů téhož seriálu (posledních pár dílů).
    /// Ukládá se po rozpoznání titulků i po klepnutí na Další díl.
    enum Learned {
        private static let key = "creditsBeforeEnd"

        static func remember(series: String, beforeEnd: Double) {
            guard beforeEnd >= 15, beforeEnd <= 900 else { return }
            var all = UserDefaults.standard.dictionary(forKey: key) as? [String: [Double]] ?? [:]
            var values = all[series] ?? []
            values.append(beforeEnd.rounded())
            all[series] = Array(values.suffix(5))
            // Jen posledních 300 seriálů.
            if all.count > 300, let drop = all.keys.first(where: { $0 != series }) { all[drop] = nil }
            UserDefaults.standard.set(all, forKey: key)
        }

        /// Medián uložených hodnot (odolný vůči jednomu odlišnému dílu).
        static func beforeEnd(series: String) -> Double? {
            let all = UserDefaults.standard.dictionary(forKey: key) as? [String: [Double]] ?? [:]
            guard let values = all[series]?.sorted(), !values.isEmpty else { return nil }
            return values[values.count / 2]
        }
    }

    // MARK: Spojení

    /// Přednost má přesnější zdroj; další zdroje doplní jen chybějící druhy.
    static func merge(_ lists: [[SkipSegment]]) -> [SkipSegment] {
        var result: [SkipSegment] = []
        for list in lists {
            let known = Set(result.map(\.kind))
            // Prázdné úseky (třeba „recap 0:00–0:00“ z databáze) nemají smysl ukazovat ani sdílet.
            result += list.filter { segment in
                !known.contains(segment.kind) && (segment.end.map { $0 - segment.start } ?? 1) >= 1
            }
        }
        return result.sorted { $0.start < $1.start }
    }
}
