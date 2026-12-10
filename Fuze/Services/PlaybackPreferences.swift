import SwiftUI
import CryptoKit

/// Nastavení přehrávání: jazyky stop, vzhled titulků, další díl, výchozí přehrávač, překlad titulků.
/// Hodnoty jsou v UserDefaults, takže patří k profilu a synchronizují se přes iCloud.
enum PlaybackPreferences {
    // MARK: Klíče

    static let autoplayNextKey = "autoplayNext"
    /// Úvod a shrnutí se přeskočí samy (jinak jen tlačítko).
    static let autoSkipKey = "autoSkipIntro"
    /// Hledat úvod a titulky v kapitolách, databázích a titulcích.
    static let skipSegmentsKey = "skipSegments"
    static let nextSecondsKey = "nextEpisodeSeconds"
    static let defaultPlayerKey = "defaultPlayer"
    static let audioKey = "audioLanguage"
    static let audioFallbackKey = "audioLanguageFallback"
    static let subtitleKey = "subtitleLanguage"
    static let subtitleFallbackKey = "subtitleLanguageFallback"
    static let subtitleSizeKey = "subtitleSize"
    static let subtitleColorKey = "subtitleColor"
    static let subtitleBackgroundKey = "subtitleBackground"
    static let subtitlePositionKey = "subtitlePosition"
    static let subtitleBoldKey = "subtitleBold"
    static let translateKey = "subtitleTranslate"
    static let translateTargetKey = "subtitleTranslateTarget"
    static let translateEngineKey = "subtitleTranslateEngine"
    /// Pod přeloženým titulkem menším písmem i originál.
    static let showOriginalKey = "subtitleShowOriginal"

    static let keys = [
        autoplayNextKey, autoSkipKey, skipSegmentsKey, nextSecondsKey, defaultPlayerKey, audioKey, audioFallbackKey, subtitleKey,
        subtitleFallbackKey, subtitleSizeKey, subtitleColorKey, subtitleBackgroundKey, subtitlePositionKey,
        subtitleBoldKey, translateKey, translateTargetKey, translateEngineKey, showOriginalKey,
    ]

    private static var defaults: UserDefaults { .standard }

    // MARK: Další díl

    static var autoplayNext: Bool { defaults.object(forKey: autoplayNextKey) as? Bool ?? true }
    static var autoSkip: Bool { defaults.bool(forKey: autoSkipKey) }
    static var skipSegments: Bool { defaults.object(forKey: skipSegmentsKey) as? Bool ?? true }
    /// Při odchodu na plochu přejít do obrazu v obraze.
    static let autoPiPKey = "autoPiP"
    /// Obraz se kreslí z paměti i v přehrávači, okno PiP je tak pořád připravené.
    static let pipFromMemoryKey = "pipFromMemory"
    static var pipFromMemory: Bool { defaults.bool(forKey: pipFromMemoryKey) }
    static var autoPiP: Bool { defaults.object(forKey: autoPiPKey) as? Bool ?? true }
    /// mpv kreslí přes `vo=avfoundation` přímo do vrstvy PiP (místo Metalu a přepínání výstupu).
    /// Projeví se při dalším spuštění přehrávače.
    static let avfoundationOutputKey = "mpvAVFoundationOutput"
    static var avfoundationOutput: Bool { defaults.object(forKey: avfoundationOutputKey) as? Bool ?? true }
    /// Titulky skládané přímo do snímku (vidět i v okně PiP). Každý snímek se pak ale převádí
    /// přes Core Image (16bit float, jiný barevný prostor), takže okno PiP má jiné barvy a jas.
    /// Vypnuté: snímky jdou z dekodéru beze změny, titulky jsou jen v přehrávači.
    /// Přehrávač jen na šířku (otočení na výšku se ignoruje).
    static let landscapeOnlyKey = "playerLandscapeOnly"
    static var landscapeOnly: Bool { defaults.bool(forKey: landscapeOnlyKey) }

    static let pipSubtitlesKey = "mpvAVFoundationCompositeSubtitles"
    static var pipSubtitles: Bool { defaults.object(forKey: pipSubtitlesKey) as? Bool ?? false }
    /// V přehrávači ukázat, co se o úvodu a titulcích zjistilo.
    static let skipDiagnosticsKey = "skipDiagnostics"
    static var skipDiagnostics: Bool { defaults.bool(forKey: skipDiagnosticsKey) }

    static let nextSecondsOptions = [5, 10, 20, 30, 45, 60, 90]
    static var nextSeconds: Int {
        let value = defaults.integer(forKey: nextSecondsKey)
        return value > 0 ? value : 30
    }

    // MARK: Jazyky

    struct Language: Hashable, Identifiable {
        let code: String
        /// Kódy, které se ve stopách vyskytují (ISO 639-1 i -2).
        let aliases: [String]
        var id: String { code }
        var name: String { Locale.current.localizedString(forLanguageCode: code)?.capitalized ?? code }
    }

    static let languages: [Language] = [
        Language(code: "cs", aliases: ["cs", "cze", "ces"]),
        Language(code: "sk", aliases: ["sk", "slo", "slk"]),
        Language(code: "en", aliases: ["en", "eng"]),
        Language(code: "de", aliases: ["de", "ger", "deu"]),
        Language(code: "pl", aliases: ["pl", "pol"]),
        Language(code: "hu", aliases: ["hu", "hun"]),
        Language(code: "fr", aliases: ["fr", "fre", "fra"]),
        Language(code: "es", aliases: ["es", "spa"]),
        Language(code: "it", aliases: ["it", "ita"]),
        Language(code: "ru", aliases: ["ru", "rus"]),
        Language(code: "uk", aliases: ["uk", "ukr"]),
        Language(code: "ja", aliases: ["ja", "jpn"]),
        Language(code: "ko", aliases: ["ko", "kor"]),
        Language(code: "zh", aliases: ["zh", "chi", "zho"]),
    ]

    static func language(_ code: String) -> Language? { languages.first { $0.code == code } }

    /// Jazyky zařízení, když uživatel nic nezvolil.
    private static var deviceLanguages: [String] {
        Locale.preferredLanguages.compactMap { Locale(identifier: $0).language.languageCode?.identifier }
    }

    private static func list(_ preferred: String?, _ fallback: String?) -> String {
        var codes: [String] = []
        for code in [preferred, fallback].compactMap({ $0 }).filter({ !$0.isEmpty }) + deviceLanguages {
            for alias in language(code)?.aliases ?? [code] where !codes.contains(alias) { codes.append(alias) }
        }
        return codes.joined(separator: ",")
    }

    static var audioLanguages: String {
        list(defaults.string(forKey: audioKey), defaults.string(forKey: audioFallbackKey))
    }

    static var subtitleLanguages: String {
        list(defaults.string(forKey: subtitleKey), defaults.string(forKey: subtitleFallbackKey))
    }

    // MARK: Vzhled titulků

    static let sizeOptions: [(Double, String)] = [(0.75, "Malé"), (1.0, "Výchozí"), (1.25, "Velké"), (1.5, "Největší")]
    static var subtitleSize: Double {
        let value = defaults.double(forKey: subtitleSizeKey)
        return value > 0 ? value : 1.0
    }

    static let colorOptions: [(String, String)] = [
        ("#FFFFFF", "Bílá"), ("#FFE14D", "Žlutá"), ("#7FDBFF", "Modrá"), ("#9EF01A", "Zelená"),
    ]
    static var subtitleColor: String { defaults.string(forKey: subtitleColorKey) ?? "#FFFFFF" }
    static var subtitleBackground: Bool { defaults.bool(forKey: subtitleBackgroundKey) }
    static var showOriginal: Bool { defaults.bool(forKey: showOriginalKey) }
    static var subtitleBold: Bool { defaults.object(forKey: subtitleBoldKey) as? Bool ?? true }

    /// Výška od spodního okraje v procentech (100 = úplně dole).
    static let positionOptions: [(Int, String)] = [(100, "Dole"), (95, "Výš"), (90, "Ještě výš")]
    static var subtitlePosition: Int {
        let value = defaults.integer(forKey: subtitlePositionKey)
        return value > 0 ? value : 100
    }

    static func color(_ hex: String) -> Color {
        let value = Int(hex.dropFirst(), radix: 16) ?? 0xFFFFFF
        return Color(red: Double((value >> 16) & 0xFF) / 255, green: Double((value >> 8) & 0xFF) / 255,
                     blue: Double(value & 0xFF) / 255)
    }

    /// Volby pro mpv při spuštění přehrávače.
    static var mpvOptions: [String: String] {
        var options = [
            "alang": audioLanguages,
            "slang": subtitleLanguages,
            "sub-scale": String(subtitleSize),
            "sub-color": subtitleColor,
            "sub-bold": subtitleBold ? "yes" : "no",
            "sub-pos": String(subtitlePosition),
            "sub-border-size": "2.5",
            "sub-shadow-offset": "1",
            // Vzhled platí i pro titulky ASS, jinak by měly vlastní styl.
            "sub-ass-override": "force",
        ]
        if subtitleBackground {
            options["sub-border-style"] = "opaque-box"
            options["sub-back-color"] = "#99000000"
        }
        return options
    }

    // MARK: Výchozí přehrávač

    enum Player: String, CaseIterable, Identifiable {
        case fuze, vlcKit, aether, infuse, vlc, outplayer, senplayer, vidhub
        var id: String { rawValue }

        /// Přehrává se přímo ve Fuze (vlastní přehrávač nebo VLC v aplikaci).
        var isInternal: Bool { self == .fuze || self == .vlcKit || self == .aether }

        /// VLC a AetherEngine jsou v sestavení volitelné (scripts/select-players.py, CI).
        var isAvailable: Bool {
            switch self {
            case .vlcKit:
                #if canImport(VLCKit)
                return true
                #else
                return false
                #endif
            case .aether:
                #if canImport(AetherBridge)
                return true
                #else
                return false
                #endif
            default:
                return true
            }
        }

        static var available: [Player] { allCases.filter(\.isAvailable) }

        var name: String {
            switch self {
            case .fuze: "Fuze (v aplikaci)"
            case .vlcKit: "VLC (v aplikaci)"
            case .aether: "AetherEngine (v aplikaci, zkušebně)"
            case .infuse: "Infuse"
            case .vlc: "VLC (aplikace)"
            case .outplayer: "Outplayer"
            case .senplayer: "SenPlayer"
            case .vidhub: "VidHub"
            }
        }

        /// Adresa pro předání streamu do aplikace.
        func url(for stream: String) -> URL? {
            guard !isInternal,
                  let encoded = stream.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else { return nil }
            switch self {
            case .fuze, .vlcKit, .aether: return nil
            case .infuse: return URL(string: "infuse://x-callback-url/play?url=\(encoded)")
            case .vlc: return URL(string: "vlc-x-callback://x-callback-url/stream?url=\(encoded)")
            case .outplayer: return URL(string: "outplayer://\(stream)")
            case .senplayer: return URL(string: "senplayer://x-callback-url/play?url=\(encoded)")
            case .vidhub: return URL(string: "open-vidhub://x-callback-url/open?url=\(encoded)")
            }
        }
    }

    static var defaultPlayer: Player {
        let player = Player(rawValue: defaults.string(forKey: defaultPlayerKey) ?? "") ?? .fuze
        return player.isAvailable ? player : .fuze
    }

    // MARK: Překlad titulků

    static var translate: Bool { defaults.bool(forKey: translateKey) }
    static var translateTarget: String? {
        let value = defaults.string(forKey: translateTargetKey)
        return value?.isEmpty == false ? value : nil
    }

    /// Čím se titulky překládají. Jestli překladač v iOS umí cílový jazyk, zjišťuje Nastavení za běhu.
    enum TranslationEngine: String, CaseIterable, Identifiable {
        case google, deepl, gemini, openai, offline, onDevice
        var id: String { rawValue }

        /// Jazykový model přes API: překládá po dávkách celé scény.
        var llm: LLMTranslator.Provider? {
            switch self {
            case .gemini: .gemini
            case .openai: .openai
            default: nil
            }
        }

        var name: String {
            switch self {
            case .google: "Google (online)"
            case .deepl: "DeepL (API klíč)"
            case .gemini: "Gemini (API klíč)"
            case .openai: "ChatGPT (API klíč)"
            case .offline: "Offline model (z angličtiny)"
            case .onDevice: "V zařízení (Apple)"
            }
        }
    }

    static var translateEngine: TranslationEngine {
        TranslationEngine(rawValue: defaults.string(forKey: translateEngineKey) ?? "") ?? .google
    }

    /// Překlad zapnutý v Nastavení, nebo kvůli OpenSubtitles (anglické titulky místo chybějících).
    static var translationActive: Bool {
        (translate && translateTarget != nil) || OpenSubtitlesSettings.translatesFallback
    }

    /// Cílový jazyk překladu: z Nastavení, jinak jazyk titulků z OpenSubtitles.
    static var activeTarget: String? {
        if translate, let translateTarget { return translateTarget }
        return OpenSubtitlesSettings.translatesFallback ? OpenSubtitlesSettings.language : nil
    }

    /// Překladač: z Nastavení, u záložních anglických titulků z OpenSubtitles offline model.
    static var activeEngine: TranslationEngine {
        translate && translateTarget != nil ? translateEngine : .offline
    }
}

/// Online překlad titulků (Google bez klíče nebo DeepL s vlastním klíčem).
enum OnlineTranslator {
    static let deeplKeychainKey = "deeplKey"

    static var deeplKey: String? {
        Keychain.read(deeplKeychainKey).flatMap { String(data: $0, encoding: .utf8) }.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// `context` jsou předchozí repliky; ovlivní překlad, ale nepřekládají se (vrací se jen `text`).
    static func translate(_ text: String, to target: String,
                          engine: PlaybackPreferences.TranslationEngine, context: [String] = []) async throws -> String {
        switch engine {
        case .deepl: try await deepl(text, to: target, context: context)
        case .gemini, .openai:
            try await LLMTranslator.shared.translate(text, upcoming: [], provider: engine.llm ?? .gemini, target: target,
                                                     characters: [])
        case .offline: try await OfflineTranslator.shared.translate(text, to: target, scene: "live",
                                                                     newScene: context.isEmpty, urgent: true)
        default: try await googleWithContext(text, to: target, context: context)
        }
    }

    /// Google nemá parametr pro kontext: předchozí repliky se pošlou na samostatných řádcích
    /// a z překladu se vezme poslední řádek. Když počet řádků nesedí, přeloží se replika sama.
    private static func googleWithContext(_ text: String, to target: String, context: [String]) async throws -> String {
        let previous = context.suffix(2).map { $0.replacingOccurrences(of: "\n", with: " ") }
        guard !previous.isEmpty else { return try await google(text, to: target) }
        let source = (previous + [text.replacingOccurrences(of: "\n", with: " ")]).joined(separator: "\n")
        let result = try await google(source, to: target)
        let lines = result.split(separator: "\n", omittingEmptySubsequences: true)
        guard lines.count == previous.count + 1, let last = lines.last else { return try await google(text, to: target) }
        return last.trimmingCharacters(in: .whitespaces)
    }

    /// Veřejné rozhraní webového Překladače Google (bez klíče, neoficiální).
    private static func google(_ text: String, to target: String) async throws -> String {
        var components = URLComponents(string: "https://translate.googleapis.com/translate_a/single")!
        components.queryItems = [
            URLQueryItem(name: "client", value: "gtx"), URLQueryItem(name: "sl", value: "auto"),
            URLQueryItem(name: "tl", value: target), URLQueryItem(name: "dt", value: "t"),
            URLQueryItem(name: "q", value: text),
        ]
        var request = URLRequest(url: components.url!, timeoutInterval: 10)
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let root = try JSONSerialization.jsonObject(with: data) as? [Any],
              let parts = root.first as? [Any] else { throw URLError(.badServerResponse) }
        let result = parts.compactMap { ($0 as? [Any])?.first as? String }.joined()
        guard !result.isEmpty else { throw URLError(.cannotParseResponse) }
        return result
    }

    /// Spotřeba znaků z účtu DeepL (ověří i klíč).
    static func deeplUsage(key candidate: String? = nil) async throws -> (used: Int, limit: Int) {
        guard let key = candidate ?? deeplKey else { throw URLError(.userAuthenticationRequired) }
        let host = key.hasSuffix(":fx") ? "api-free.deepl.com" : "api.deepl.com"
        var request = URLRequest(url: URL(string: "https://\(host)/v2/usage")!, timeoutInterval: 10)
        request.setValue("DeepL-Auth-Key \(key)", forHTTPHeaderField: "Authorization")
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            throw NSError(domain: "DeepL", code: status, userInfo: [NSLocalizedDescriptionKey:
                status == 403 ? "Neplatný klíč DeepL." : "DeepL odpověděl chybou \(status)."])
        }
        struct Usage: Decodable {
            let character_count: Int
            let character_limit: Int
        }
        let usage = try JSONDecoder().decode(Usage.self, from: data)
        return (usage.character_count, usage.character_limit)
    }

    private static func deepl(_ text: String, to target: String, context: [String]) async throws -> String {
        guard let key = deeplKey else { throw URLError(.userAuthenticationRequired) }
        // Klíče bezplatného účtu končí na „:fx“ a mají vlastní adresu.
        let host = key.hasSuffix(":fx") ? "api-free.deepl.com" : "api.deepl.com"
        var request = URLRequest(url: URL(string: "https://\(host)/v2/translate")!, timeoutInterval: 10)
        request.httpMethod = "POST"
        request.setValue("DeepL-Auth-Key \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body: [String: Any] = ["text": [text], "target_lang": target.uppercased(), "preserve_formatting": true]
        // DeepL umí kontext, který se nepřekládá ani nepočítá do limitu znaků.
        if !context.isEmpty { body["context"] = context.joined(separator: "\n") }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: request)
        struct Reply: Decodable {
            struct Item: Decodable { let text: String }
            let translations: [Item]
        }
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let first = try JSONDecoder().decode(Reply.self, from: data).translations.first
        else { throw URLError(.badServerResponse) }
        return first.text
    }
}

/// Přeložené titulky se ukládají na 7 dní, aby se při dalším sledování neposílaly znovu.
enum TranslationCache {
    private static let maxAge: TimeInterval = 7 * 86_400

    private static var directory: URL {
        URL.cachesDirectory.appending(path: "Translations", directoryHint: .isDirectory)
    }

    /// Klíč podle videa, překladače a cílového jazyka.
    static func key(video: String, engine: PlaybackPreferences.TranslationEngine, target: String) -> String {
        let raw = "\(video)|\(engine.rawValue)|\(target)"
        return SHA256.hash(data: Data(raw.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func load(_ key: String) -> [String: String] {
        prune()
        let file = directory.appending(path: "\(key).json")
        guard let data = try? Data(contentsOf: file) else { return [:] }
        return (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
    }

    static func save(_ key: String, _ translations: [String: String]) {
        // Nepřeložené řádky (chyba překladu) se neukládají, příště se zkusí znovu.
        let kept = translations.filter { $0.key != $0.value }
        guard !kept.isEmpty, let data = try? JSONEncoder().encode(kept) else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: directory.appending(path: "\(key).json"), options: .atomic)
    }

    /// Velikost uložených překladů a počet videí.
    static func usage() -> (bytes: Int64, videos: Int) {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        let bytes = files.reduce(Int64(0)) { $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        return (bytes, files.count)
    }

    /// Smaže všechny uložené překlady titulků; příště se přeloží znovu.
    static func clear() {
        try? FileManager.default.removeItem(at: directory)
    }

    private static func prune() {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey]
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))) ?? []
        for file in files {
            let date = (try? file.resourceValues(forKeys: keys).contentModificationDate) ?? .distantPast
            if Date.now.timeIntervalSince(date) > maxAge { try? FileManager.default.removeItem(at: file) }
        }
    }
}


/// Zdroj metadat (názvy, popisy, obrázky) zvlášť pro filmy a seriály: TMDB, nebo doplněk
/// (Stream Cinema – data z vlastního API). Druhý zdroj může doplnit, co hlavní nemá.
enum MetadataPreferences {
    enum Source: String, CaseIterable, Identifiable {
        case tmdb, addon
        var id: String { rawValue }
    }

    static func primaryKey(_ type: String) -> String { type == "series" ? "metaPrimarySeries" : "metaPrimaryMovie" }
    static func fallbackKey(_ type: String) -> String { type == "series" ? "metaFallbackSeries" : "metaFallbackMovie" }

    static func primary(for type: String) -> Source {
        Source(rawValue: UserDefaults.standard.string(forKey: primaryKey(type)) ?? "") ?? .tmdb
    }

    static func fallback(for type: String) -> Bool {
        UserDefaults.standard.object(forKey: fallbackKey(type)) as? Bool ?? true
    }

    /// Rozšířené Informace v detailu (režie, scénář, premiéra, žánr, jazyk, přístupnost).
    static let extendedKey = "metaExtendedInfo"
    static var extended: Bool { UserDefaults.standard.bool(forKey: extendedKey) }

    /// Do klíče mezipaměti: po změně nastavení se údaje složí znovu.
    static func signature(for type: String) -> String { "\(primary(for: type).rawValue)\(fallback(for: type) ? 1 : 0)" }
}
