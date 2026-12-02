import SwiftUI

/// Nastavení přehrávání: jazyky stop, vzhled titulků, další díl, výchozí přehrávač, překlad titulků.
/// Hodnoty jsou v UserDefaults, takže patří k profilu a synchronizují se přes iCloud.
enum PlaybackPreferences {
    // MARK: Klíče

    static let autoplayNextKey = "autoplayNext"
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

    static let keys = [
        autoplayNextKey, nextSecondsKey, defaultPlayerKey, audioKey, audioFallbackKey, subtitleKey,
        subtitleFallbackKey, subtitleSizeKey, subtitleColorKey, subtitleBackgroundKey, subtitlePositionKey,
        subtitleBoldKey, translateKey, translateTargetKey,
    ]

    private static var defaults: UserDefaults { .standard }

    // MARK: Další díl

    static var autoplayNext: Bool { defaults.object(forKey: autoplayNextKey) as? Bool ?? true }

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
        case fuze, infuse, vlc, outplayer, senplayer, vidhub
        var id: String { rawValue }

        var name: String {
            switch self {
            case .fuze: "Fuze (v aplikaci)"
            case .infuse: "Infuse"
            case .vlc: "VLC"
            case .outplayer: "Outplayer"
            case .senplayer: "SenPlayer"
            case .vidhub: "VidHub"
            }
        }

        /// Adresa pro předání streamu do aplikace.
        func url(for stream: String) -> URL? {
            guard self != .fuze,
                  let encoded = stream.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else { return nil }
            switch self {
            case .fuze: return nil
            case .infuse: return URL(string: "infuse://x-callback-url/play?url=\(encoded)")
            case .vlc: return URL(string: "vlc-x-callback://x-callback-url/stream?url=\(encoded)")
            case .outplayer: return URL(string: "outplayer://\(stream)")
            case .senplayer: return URL(string: "senplayer://x-callback-url/play?url=\(encoded)")
            case .vidhub: return URL(string: "open-vidhub://x-callback-url/open?url=\(encoded)")
            }
        }
    }

    static var defaultPlayer: Player {
        Player(rawValue: defaults.string(forKey: defaultPlayerKey) ?? "") ?? .fuze
    }

    // MARK: Překlad titulků

    static var translate: Bool { defaults.bool(forKey: translateKey) }
    static var translateTarget: String? {
        let value = defaults.string(forKey: translateTargetKey)
        return value?.isEmpty == false ? value : nil
    }
}
