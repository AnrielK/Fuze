import Foundation
import CryptoKit
import NaturalLanguage

/// Nastavení OpenSubtitles (opensubtitles.com, REST API v1).
/// API klíč a heslo jsou v Keychainu, ostatní v UserDefaults zařízení.
enum OpenSubtitlesSettings {
    static let autoKey = "openSubtitlesAuto"
    static let languageKey = "openSubtitlesLanguage"
    static let fallbackKey = "openSubtitlesTranslateFallback"
    static let hashKey = "openSubtitlesHash"
    static let userKey = "openSubtitlesUser"
    static let apiKeyKeychain = "openSubtitlesKey"
    static let passwordKeychain = "openSubtitlesPassword"

    private static var defaults: UserDefaults { .standard }

    static var apiKey: String? {
        get { Keychain.read(apiKeyKeychain).flatMap { String(data: $0, encoding: .utf8) }.flatMap { $0.isEmpty ? nil : $0 } }
        set {
            if let newValue, !newValue.isEmpty { _ = Keychain.write(Data(newValue.utf8), for: apiKeyKeychain) }
            else { Keychain.delete(apiKeyKeychain) }
        }
    }

    static var username: String? {
        get { defaults.string(forKey: userKey).flatMap { $0.isEmpty ? nil : $0 } }
        set { defaults.set(newValue, forKey: userKey) }
    }

    static var password: String? {
        get { Keychain.read(passwordKeychain).flatMap { String(data: $0, encoding: .utf8) }.flatMap { $0.isEmpty ? nil : $0 } }
        set {
            if let newValue, !newValue.isEmpty { _ = Keychain.write(Data(newValue.utf8), for: passwordKeychain) }
            else { Keychain.delete(passwordKeychain) }
        }
    }

    static var isConfigured: Bool { apiKey != nil }

    /// Po spuštění videa se titulky vyhledají a vyberou samy.
    static var autoSearch: Bool { isConfigured && defaults.bool(forKey: autoKey) }

    /// Jazyk hledaných titulků; bez volby preferované titulky z Nastavení, jinak čeština.
    static var language: String {
        if let value = defaults.string(forKey: languageKey), !value.isEmpty { return value }
        if let value = defaults.string(forKey: PlaybackPreferences.subtitleKey), !value.isEmpty { return value }
        return "cs"
    }

    /// Otisk souboru přes dva malé úseky (začátek a konec) se smí stahovat; přesná shoda s videem.
    static var usesHash: Bool { defaults.object(forKey: hashKey) as? Bool ?? true }

    /// Když titulky v jazyce chybí, vezmou se anglické a přeloží offline modelem.
    /// Jen když je model stažený a umí cílový jazyk.
    /// Volá se z hlavního vlákna (přehrávač, Nastavení).
    static var translatesFallback: Bool {
        guard autoSearch, defaults.bool(forKey: fallbackKey), language != "en" else { return false }
        let languages = MainActor.assumeIsolated { OfflineModelStore.shared.installedVariant?.languages }
        return languages?.contains(language) ?? false
    }
}

/// Vyhledání a stažení titulků z OpenSubtitles.
/// Titulky se vybírají tak, aby seděly na video: nejdřív podle otisku souboru (OSDb hash),
/// pak podle názvu vydání a nakonec se ověří, že poslední titulek odpovídá délce videa.
actor OpenSubtitles {
    static let shared = OpenSubtitles()

    struct Subtitle: Identifiable, Hashable, Sendable {
        let fileID: Int
        let language: String
        let release: String
        let hashMatch: Bool
        let downloads: Int
        let machineTranslated: Bool
        let hearingImpaired: Bool
        let trusted: Bool
        var id: Int { fileID }

        var languageName: String {
            Locale.current.localizedString(forLanguageCode: language)?.capitalized ?? language
        }
    }

    struct Pick: Sendable {
        let subtitle: Subtitle
        let file: URL
    }

    struct Result: Sendable {
        var candidates: [Subtitle] = []
        var pick: Pick?
        /// Proč se nic nevybralo (zobrazí se v přehrávači).
        var message: String?
    }

    enum Failure: LocalizedError {
        case missingKey, badStatus(Int, String?), quota(String?)

        var errorDescription: String? {
            switch self {
            case .missingKey: "Chybí API klíč OpenSubtitles (Nastavení → Titulky → OpenSubtitles)."
            case .badStatus(let code, let message): "OpenSubtitles: \(message ?? "chyba \(code)")"
            case .quota(let message): "OpenSubtitles: \(message ?? "vyčerpaný denní limit stažení")"
            }
        }
    }

    private static let userAgent: String = {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
        return "Fuze v\(version)"
    }()

    private var token: String?
    private var host = "api.opensubtitles.com"
    /// Kolik stažení zbývá (z poslední odpovědi), pro Nastavení.
    private(set) var remaining: Int?

    private let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 15
        return URLSession(configuration: config)
    }()

    // MARK: Účet

    /// Přihlášení zvýší denní limit stažení (bez účtu jen pár stažení z jedné IP adresy).
    @discardableResult
    func login() async throws -> Int? {
        guard let user = OpenSubtitlesSettings.username, let password = OpenSubtitlesSettings.password else {
            token = nil
            return nil
        }
        struct Body: Encodable { let username: String; let password: String }
        struct Reply: Decodable {
            struct User: Decodable { let allowedDownloads: Int?; let remainingDownloads: Int? }
            let token: String?
            let baseUrl: String?
            let user: User?
        }
        let reply: Reply = try await request("login", method: "POST", body: Body(username: user, password: password),
                                             authorized: false)
        token = reply.token
        if let base = reply.baseUrl, !base.isEmpty { host = base }
        remaining = reply.user?.remainingDownloads ?? reply.user?.allowedDownloads
        return remaining
    }

    func logout() {
        token = nil
        host = "api.opensubtitles.com"
    }

    /// Ověří klíč (a účet, pokud je vyplněný); vrací zbývající stažení, pokud je server pošle.
    func verify() async throws -> Int? {
        logout()
        if OpenSubtitlesSettings.username != nil { return try await login() }
        struct Reply: Decodable { let data: [Lossy<Item>]? }
        let _: Reply = try await request("subtitles", query: [("imdb_id", "133093"), ("languages", "en")])
        return nil
    }

    // MARK: Hledání

    /// Najde titulky k videu a vybere ty, které na něj sedí.
    /// - `languages`: v pořadí přednosti (např. čeština, pak angličtina k překladu).
    /// - `duration`: délka videa v sekundách (0 = neznámá, délka se pak neověřuje).
    func autoPick(id: String, type: String, season: Int?, episode: Int?, video: URL, headers: [String: String],
                  release: String = "", duration: Double, languages: [String]) async -> Result {
        var result = Result()
        guard OpenSubtitlesSettings.isConfigured else {
            result.message = Failure.missingKey.errorDescription
            return result
        }
        // Dřívější výběr pro stejné video se použije bez dalšího stahování.
        // Znovu se ověří délka: výběr mohl vzniknout s volnější kontrolou.
        if let saved = savedPick(for: id, languages: languages), Self.fits(saved.file, duration: duration) {
            result.pick = saved
        }
        // Otisk jen když se bude vybírat (dva malé úseky souboru ze serveru).
        let hash = result.pick == nil && OpenSubtitlesSettings.usesHash ? await Self.hash(video, headers: headers) : nil
        do {
            result.candidates = try await search(id: id, type: type, season: season, episode: episode,
                                                 languages: languages, hash: hash)
        } catch {
            result.message = error.localizedDescription
            return result
        }
        if result.pick != nil { return result }
        let name = Self.releaseName(video) + " " + release
        for language in languages {
            let ranked = result.candidates.filter { $0.language == language }
                .sorted { Self.score($0, name: name) > Self.score($1, name: name) }
            // Každé stažení se počítá do denního limitu: ověří se nejvýš dva nejlepší kandidáti.
            for candidate in ranked.prefix(2) {
                do {
                    let file = try await download(candidate, for: id)
                    // I shoda otisku se ověří (otisky se v databázi občas spletou).
                    if Self.fits(file, duration: duration) {
                        let pick = Pick(subtitle: candidate, file: file)
                        save(pick, for: id)
                        result.pick = pick
                        return result
                    }
                } catch {
                    result.message = error.localizedDescription
                    if let failure = error as? Failure, case .quota = failure { return result }
                }
            }
        }
        if result.message == nil {
            result.message = result.candidates.isEmpty
                ? "OpenSubtitles k tomuto videu nic nenašel" + Self.describe(id: id, season: season, episode: episode) + "."
                : "Žádné titulky z OpenSubtitles nesedí na délku videa. Vybrat je můžeš ručně v nabídce titulků."
        }
        return result
    }

    /// Hledá každý jazyk zvlášť: společný dotaz vrací jen první stránku seřazenou napříč jazyky,
    /// takže by v ní české titulky zapadly mezi anglickými.
    func search(id: String, type: String, season: Int?, episode: Int?, languages: [String],
                hash: String?) async throws -> [Subtitle] {
        var result: [Subtitle] = []
        var firstError: Error?
        for language in languages {
            do {
                result += try await search(id: id, type: type, season: season, episode: episode,
                                           language: language, hash: hash)
            } catch {
                firstError = firstError ?? error
            }
        }
        if result.isEmpty, let firstError { throw firstError }
        return result
    }

    private func search(id: String, type: String, season: Int?, episode: Int?, language: String,
                        hash: String?) async throws -> [Subtitle] {
        var query: [(String, String)] = [("languages", language), ("order_by", "download_count"),
                                         ("order_direction", "desc")]
        let ids = Self.parse(id: id, season: season, episode: episode)
        let isEpisode = type == "series" || ids.season != nil
        if let imdb = ids.imdb {
            query.append((isEpisode ? "parent_imdb_id" : "imdb_id", imdb))
        } else if let tmdb = ids.tmdb {
            query.append((isEpisode ? "parent_tmdb_id" : "tmdb_id", tmdb))
        } else if hash == nil {
            return []
        }
        if isEpisode {
            if let season = ids.season { query.append(("season_number", String(season))) }
            if let episode = ids.episode { query.append(("episode_number", String(episode))) }
        }
        if let hash { query.append(("moviehash", hash)) }
        struct Reply: Decodable { let data: [Lossy<Item>]? }
        var reply: Reply = try await request("subtitles", query: query)
        // Katalog může u epizody poslat IMDb ID samotné epizody, ne seriálu: parent_imdb_id
        // pak nenajde nic. Zkusí se tedy ještě jako ID epizody (bez čísla řady a dílu).
        if isEpisode, reply.data?.isEmpty ?? true, ids.imdb != nil || ids.tmdb != nil {
            var retry = query.filter { !["parent_imdb_id", "parent_tmdb_id", "season_number", "episode_number"].contains($0.0) }
            if let imdb = ids.imdb { retry.append(("imdb_id", imdb)) } else if let tmdb = ids.tmdb { retry.append(("tmdb_id", tmdb)) }
            reply = try await request("subtitles", query: retry)
        }
        return (reply.data ?? []).compactMap(\.value).flatMap { item -> [Subtitle] in
            let a = item.attributes
            return (a.files ?? []).map { file in
                // Server někdy vrací jazyk jinak zapsaný (pt-PT…); řadí se podle dotazu.
                Subtitle(fileID: file.fileId, language: a.language.map { $0.lowercased().hasPrefix(language) ? language : $0 } ?? language,
                         release: a.release ?? file.fileName ?? "",
                         hashMatch: a.moviehashMatch ?? false, downloads: a.downloadCount ?? 0,
                         machineTranslated: (a.machineTranslated ?? false) || (a.aiTranslated ?? false),
                         hearingImpaired: a.hearingImpaired ?? false, trusted: a.fromTrusted ?? false)
            }
        }
    }

    /// Stáhne soubor titulků (ze schránky, pokud už jednou stažený byl).
    func download(_ subtitle: Subtitle, for id: String) async throws -> URL {
        let file = Self.directory.appending(path: "\(Self.digest(id))-\(subtitle.fileID).srt")
        if FileManager.default.fileExists(atPath: file.path) { return file }
        if token == nil, OpenSubtitlesSettings.username != nil { _ = try? await login() }
        struct Body: Encodable { let fileId: Int; let subFormat: String }
        struct Reply: Decodable { let link: String?; let remaining: Int?; let message: String? }
        let reply: Reply = try await request("download", method: "POST", body: Body(fileId: subtitle.fileID, subFormat: "srt"))
        remaining = reply.remaining ?? remaining
        guard let link = reply.link, let url = URL(string: link) else { throw Failure.quota(reply.message) }
        let (data, response) = try await session.data(from: url)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw Failure.badStatus(http.statusCode, nil)
        }
        try FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)
        try data.write(to: file, options: .atomic)
        // Seznam stažených k videu: při dalším přehrání se nabídnou mezi stopami bez stahování.
        var index = loadDownloads()
        var list = index[Self.digest(id)] ?? []
        if !list.contains(where: { $0.fileID == subtitle.fileID }) {
            list.append(SavedSubtitle(fileID: subtitle.fileID, language: subtitle.language, release: subtitle.release,
                                      hashMatch: subtitle.hashMatch))
        }
        index[Self.digest(id)] = list
        try? JSONEncoder().encode(index).write(to: Self.downloadsFile, options: .atomic)
        return file
    }

    /// Už stažené titulky k videu, které sedí na jeho délku (nic se nestahuje).
    /// Soubory se hledají přímo ve složce (i stažené před zavedením seznamu); jazyk a název
    /// vydání ze seznamu stažených nebo z uloženého výběru. Naposledy použité jsou první.
    func downloaded(for id: String, duration: Double) -> [Pick] {
        let prefix = "\(Self.digest(id))-"
        let names = (try? FileManager.default.contentsOfDirectory(atPath: Self.directory.path)) ?? []
        var known: [Int: SavedSubtitle] = [:]
        for saved in loadDownloads()[Self.digest(id)] ?? [] { known[saved.fileID] = saved }
        let last = loadPicks()[Self.digest(id)]?.subtitle
        if let last { known[last.fileID] = last }
        let picks: [Pick] = names.compactMap { name in
            guard name.hasPrefix(prefix), name.hasSuffix(".srt"),
                  let fileID = Int(name.dropFirst(prefix.count).dropLast(4)) else { return nil }
            let file = Self.directory.appending(path: name)
            guard Self.fits(file, duration: duration) else { return nil }
            var saved = known[fileID]
            // Starší stažení bez zapsaného jazyka: pozná se z textu a zapíše, ať se to příště nepočítá.
            if saved == nil || saved?.language.isEmpty == true || saved?.language == "und",
               let language = Self.detectLanguage(file) {
                saved = SavedSubtitle(fileID: fileID, language: language, release: saved?.release ?? "",
                                      hashMatch: saved?.hashMatch ?? false)
                record(saved!, for: id)
            }
            return Pick(subtitle: Subtitle(fileID: fileID, language: saved?.language ?? "und", release: saved?.release ?? "",
                                           hashMatch: saved?.hashMatch ?? false, downloads: 0, machineTranslated: false,
                                           hearingImpaired: false, trusted: false), file: file)
        }
        return picks.sorted { ($0.subtitle.fileID == last?.fileID ? 0 : 1) < ($1.subtitle.fileID == last?.fileID ? 0 : 1) }
    }

    /// Jazyk titulků podle textu (prvních pár set replik), kód ISO 639-1.
    static func detectLanguage(_ file: URL) -> String? {
        guard let data = try? Data(contentsOf: file) else { return nil }
        let text = SubtitleFile.parse(data, fileExtension: "srt").prefix(300).map(\.text).joined(separator: "\n")
        guard text.count > 100 else { return nil }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        return recognizer.dominantLanguage.map { String($0.rawValue.prefix(2)) }
    }

    private func record(_ subtitle: SavedSubtitle, for id: String) {
        var index = loadDownloads()
        var list = (index[Self.digest(id)] ?? []).filter { $0.fileID != subtitle.fileID }
        list.append(subtitle)
        index[Self.digest(id)] = list
        try? JSONEncoder().encode(index).write(to: Self.downloadsFile, options: .atomic)
    }

    /// Naposledy použité titulky k videu (zapnou se samy při dalším přehrání).
    func lastUsed(for id: String) -> Int? { loadPicks()[Self.digest(id)]?.subtitle.fileID }

    /// Zapamatuje ručně vybrané titulky jako naposledy použité.
    func remember(_ subtitle: Subtitle, file: URL, for id: String) {
        save(Pick(subtitle: subtitle, file: file), for: id)
    }

    private static var downloadsFile: URL { directory.appending(path: "downloads.json") }

    private func loadDownloads() -> [String: [SavedSubtitle]] {
        (try? Data(contentsOf: Self.downloadsFile)).flatMap { try? JSONDecoder().decode([String: [SavedSubtitle]].self, from: $0) } ?? [:]
    }

    // MARK: Výběr

    /// Poslední titulek musí skončit před koncem videa a nejdřív ve čtyřech pětinách
    /// (na konci bývají titulky tvůrců bez dialogů). Jiný střih nebo snímková frekvence se tak pozná.
    static func fits(_ file: URL, duration: Double) -> Bool {
        guard duration > 60 else { return true }
        guard let data = try? Data(contentsOf: file) else { return false }
        let cues = SubtitleFile.parse(data, fileExtension: "srt")
        guard let last = cues.map(\.end).max(), let first = cues.map(\.start).min() else { return false }
        // Na titulky tvůrců na konci zbývá 10 % délky, nejméně 5 a nejvýš 15 minut. Užší než dřív:
        // kino verze (163 min) na režisérské (196 min) by s pětinou rezervy prošla.
        let credits = min(max(duration * 0.1, 300), 900)
        return last <= duration + 3 && last >= duration - credits && first < duration * 0.25
    }

    /// Verdikt u titulků, které už jsou stažené (nic se nestahuje): sedí / nesedí na délku.
    func verdicts(_ subtitles: [Subtitle], for id: String, duration: Double) -> [Int: Bool] {
        var result: [Int: Bool] = [:]
        for subtitle in subtitles {
            let file = Self.directory.appending(path: "\(Self.digest(id))-\(subtitle.fileID).srt")
            if FileManager.default.fileExists(atPath: file.path) { result[subtitle.fileID] = Self.fits(file, duration: duration) }
        }
        return result
    }

    /// Edice (režisérská, prodloužená…) má jinou délku: shoda edice s názvem zdroje je důležitá.
    static func edition(_ text: String) -> String? {
        let lower = text.lowercased()
        let patterns = [("dc", #"(^|[^a-z])(dc|director'?s[ ._-]?cut|directors)([^a-z]|$)"#),
                        ("extended", #"extended"#), ("unrated", #"unrated|uncut"#), ("theatrical", #"theatrical"#)]
        return patterns.first { lower.range(of: $0.1, options: .regularExpression) != nil }?.0
    }

    static func score(_ subtitle: Subtitle, name: String) -> Double {
        var value: Double = subtitle.hashMatch ? 1000 : 0
        value += similarity(subtitle.release, name) * 200
        let wanted = edition(name), offered = edition(subtitle.release)
        if wanted != offered, (wanted ?? "theatrical") != (offered ?? "theatrical") { value -= 150 }
        if subtitle.trusted { value += 10 }
        if subtitle.machineTranslated { value -= 80 }
        if subtitle.hearingImpaired { value -= 3 }
        return value + Foundation.log(Double(subtitle.downloads) + 1)
    }

    /// Podobnost názvů vydání (shoda slov, např. „1080p“, „WEB-DL“, skupina).
    static func similarity(_ a: String, _ b: String) -> Double {
        func words(_ text: String) -> Set<String> {
            Set(text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init).filter { $0.count >= 2 })
        }
        let left = words(a), right = words(b)
        guard !left.isEmpty, !right.isEmpty else { return 0 }
        return Double(left.intersection(right).count) / Double(left.union(right).count)
    }

    static func releaseName(_ url: URL) -> String {
        let name = url.lastPathComponent.removingPercentEncoding ?? url.lastPathComponent
        return (name as NSString).deletingPathExtension
    }

    /// IMDb nebo TMDB ID, řada a díl z ID addonu („tt123:1:2“, „tmdb:55:1:2“, „scc:…:tt123“).
    /// Co se hledalo, do hlášky „nic nenašel“ (např. „ (IMDb tt0123, S1E1)“), ať je vidět, když katalog pošle jiné ID.
    static func describe(id: String, season: Int?, episode: Int?) -> String {
        let ids = parse(id: id, season: season, episode: episode)
        var parts: [String] = []
        if let imdb = ids.imdb { parts.append("IMDb tt" + imdb) } else if let tmdb = ids.tmdb { parts.append("TMDB " + tmdb) }
        else { parts.append("bez IMDb/TMDB ID: " + id) }
        if let s = ids.season, let e = ids.episode { parts.append("S\(s)E\(e)") }
        return " (" + parts.joined(separator: ", ") + ")"
    }

    static func parse(id: String, season: Int?, episode: Int?) -> (imdb: String?, tmdb: String?, season: Int?, episode: Int?) {
        let parts = id.split(separator: ":").map(String.init)
        var imdb: String?
        var tmdb: String?
        var numbers: [Int] = []
        for (index, part) in parts.enumerated() {
            if part.hasPrefix("tt"), Int(part.dropFirst(2)) != nil {
                imdb = String(Int(part.dropFirst(2))!)
            } else if part == "tmdb", index + 1 < parts.count, Int(parts[index + 1]) != nil {
                tmdb = parts[index + 1]
            } else if let number = Int(part), imdb != nil || tmdb != nil, part != tmdb {
                numbers.append(number)
            }
        }
        // Stream Cinema má čistá id (scc:<oid>[:řada:díl]); IMDb ID seriálu/filmu poslal doplněk
        // v metadatech zvlášť (imdb_id) a aplikace si ho zapamatovala.
        if imdb == nil, tmdb == nil, let known = IMDbRegistry.lookup(id), let number = Int(known.dropFirst(2)) {
            imdb = String(number)
        }
        let s = season ?? (numbers.count >= 2 ? numbers[numbers.count - 2] : nil)
        let e = episode ?? (numbers.count >= 2 ? numbers[numbers.count - 1] : nil)
        return (imdb, tmdb, s, e)
    }

    // MARK: Otisk souboru (OSDb hash)

    /// Velikost souboru plus součet 64bitových slov prvních a posledních 64 KiB.
    /// Stahují se jen tyto dva úseky (HTTP Range); když server rozsahy neumí, otisk se vynechá.
    static func hash(_ url: URL, headers: [String: String]) async -> String? {
        guard ["http", "https"].contains(url.scheme?.lowercased()) else { return nil }
        let chunk = 65_536
        guard let head = await range(url, headers: headers, from: 0, length: chunk),
              let size = head.total, size >= Int64(chunk * 2),
              let tail = await range(url, headers: headers, from: size - Int64(chunk), length: chunk) else { return nil }
        var value = UInt64(bitPattern: size)
        for data in [head.data, tail.data] {
            data.withUnsafeBytes { raw in
                var offset = 0
                while offset + 8 <= raw.count {
                    value &+= raw.loadUnaligned(fromByteOffset: offset, as: UInt64.self).littleEndian
                    offset += 8
                }
            }
        }
        return String(format: "%016llx", value)
    }

    private static func range(_ url: URL, headers: [String: String], from start: Int64,
                              length: Int) async -> (data: Data, total: Int64?)? {
        var request = URLRequest(url: url, timeoutInterval: 10)
        headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
        request.setValue("bytes=\(start)-\(start + Int64(length) - 1)", forHTTPHeaderField: "Range")
        guard let (bytes, response) = try? await URLSession.shared.bytes(for: request),
              let http = response as? HTTPURLResponse, http.statusCode == 206 else { return nil }
        // Čte se jen požadovaný kus, i kdyby server poslal víc.
        var data = Data(capacity: length)
        do {
            for try await byte in bytes {
                data.append(byte)
                if data.count >= length { break }
            }
        } catch { return nil }
        let total = (http.value(forHTTPHeaderField: "Content-Range")?.split(separator: "/").last).flatMap { Int64($0) }
        return (data, total)
    }

    // MARK: Uložené výběry

    private static var directory: URL { URL.cachesDirectory.appending(path: "OpenSubtitles", directoryHint: .isDirectory) }
    private static var picksFile: URL { directory.appending(path: "picks.json") }

    private struct SavedPick: Codable { let subtitle: SavedSubtitle; let file: String }
    private struct SavedSubtitle: Codable {
        let fileID: Int; let language: String; let release: String; let hashMatch: Bool
    }

    private static func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    private func loadPicks() -> [String: SavedPick] {
        (try? Data(contentsOf: Self.picksFile)).flatMap { try? JSONDecoder().decode([String: SavedPick].self, from: $0) } ?? [:]
    }

    private func savedPick(for id: String, languages: [String]) -> Pick? {
        // Jen výběr v prvním (požadovaném) jazyce; anglická záloha se při dalším přehrání zkusí nahradit.
        guard let first = languages.first, let saved = loadPicks()[Self.digest(id)], saved.subtitle.language == first else {
            return nil
        }
        let file = Self.directory.appending(path: saved.file)
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        let s = saved.subtitle
        return Pick(subtitle: Subtitle(fileID: s.fileID, language: s.language, release: s.release, hashMatch: s.hashMatch,
                                       downloads: 0, machineTranslated: false, hearingImpaired: false, trusted: false),
                    file: file)
    }

    private func save(_ pick: Pick, for id: String) {
        var picks = loadPicks()
        let s = pick.subtitle
        picks[Self.digest(id)] = SavedPick(subtitle: SavedSubtitle(fileID: s.fileID, language: s.language, release: s.release,
                                                                   hashMatch: s.hashMatch),
                                           file: pick.file.lastPathComponent)
        try? FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)
        try? JSONEncoder().encode(picks).write(to: Self.picksFile, options: .atomic)
    }

    /// Smaže stažené titulky a uložené výběry.
    static func clearCache() {
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: Síť

    private struct Item: Decodable {
        struct Attributes: Decodable {
            struct File: Decodable { let fileId: Int; let fileName: String? }
            let language: String?
            let release: String?
            let downloadCount: Int?
            let hearingImpaired: Bool?
            let machineTranslated: Bool?
            let aiTranslated: Bool?
            let fromTrusted: Bool?
            let moviehashMatch: Bool?
            let files: [File]?
        }
        let attributes: Attributes
    }

    private struct Empty: Encodable {}
    private struct ErrorMessage: Decodable { let message: String?; let errors: [String]? }

    private func request<T: Decodable>(_ path: String, method: String = "GET", query: [(String, String)] = [],
                                       authorized: Bool = true) async throws -> T {
        try await request(path, method: method, query: query, body: Optional<Empty>.none, authorized: authorized)
    }

    private func request<T: Decodable, B: Encodable>(_ path: String, method: String = "GET", query: [(String, String)] = [],
                                                     body: B?, authorized: Bool = true) async throws -> T {
        guard let key = OpenSubtitlesSettings.apiKey else { throw Failure.missingKey }
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        components.path = "/api/v1/" + path
        // Server chce parametry seřazené a malými písmeny, jinak přesměrovává.
        if !query.isEmpty {
            components.queryItems = query.sorted { $0.0 < $1.0 }.map { URLQueryItem(name: $0.0, value: $0.1.lowercased()) }
        }
        guard let url = components.url else { throw Failure.badStatus(0, nil) }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue(key, forHTTPHeaderField: "Api-Key")
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if authorized, let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let body {
            let encoder = JSONEncoder()
            encoder.keyEncodingStrategy = .convertToSnakeCase
            request.httpBody = try encoder.encode(body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard (200..<300).contains(status) else {
            let message = (try? decoder.decode(ErrorMessage.self, from: data)).flatMap { $0.message ?? $0.errors?.first }
            if status == 406 { throw Failure.quota(message) }
            if status == 401, authorized, token != nil {
                // Prošlé přihlášení: jednou znovu.
                token = nil
                if (try? await login()) != nil {
                    return try await self.request(path, method: method, query: query, body: body, authorized: authorized)
                }
            }
            throw Failure.badStatus(status, message)
        }
        return try decoder.decode(T.self, from: data)
    }
}
