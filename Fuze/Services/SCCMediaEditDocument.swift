import Foundation

/// Editovatelný obraz celého Mongo dokumentu média.
///
/// Vzniká ze **surového** JSONu (`APIClient.mediaRawJSON`), ne z `MediaDetail` —
/// ten je zploštělý view-model, který z `i18n_info_labels` vytáhne jeden titul
/// a jeden popis a zbytek zahodí. Pro editaci je potřeba dokument tak, jak leží.
///
/// **Co se needituje:** `_id`, `info_labels.mediatype`, `parent_id`,
/// `root_parent`, `children_count` a `available_streams`. První tři drží strom
/// pohromadě (film → seriál → sezóna → epizoda) a zbylé dva si počítá server.
/// Zobrazují se jen pro informaci.
///
/// **Jak se ukládá:** skalární pole jdou jako dot-path (`info_labels.year`),
/// pole a mapy (`i18n_info_labels`, `ratings`, `cast`) se posílají celé. Indexové
/// cesty typu `i18n_info_labels.0.title` jsou křehké — když mezitím někdo jiný
/// přehází pořadí, zapíše se to do špatného jazyka. Celé pole je atomické.
///
/// **Neznámé klíče přežijí.** Každý překlad i každý herec si drží svůj původní
/// slovník a editace se do něj jen vmergují, takže pole, o kterých tenhle model
/// neví, se při uložení neztratí.
struct MediaEditDocument: Equatable {

    // MARK: - Jen pro čtení

    var id = ""
    var type: MediaType = .unknown
    var parentId: String?
    var rootParent: String?
    var childrenCount: Int?
    var streamCount: Int?
    /// `inherited.*` — dědí se od rodiče, přepisovat se má nahoře.
    var inheritedStatus: String?
    var inheritedCountry: String?
    var inheritedLanguage: String?

    // MARK: - info_labels

    var originaltitle = ""
    var year = ""
    var genre = ""
    var mpaa = ""
    var status = ""
    var premiered = ""
    var firstAired = ""
    var airDate = ""
    var aired = ""
    /// `info_labels.duration` — v sekundách.
    var durationSec = ""
    var season = ""
    var episode = ""
    var director = ""
    var writer = ""

    // MARK: - Kořen dokumentu

    var country = ""
    var originalLanguage = ""
    var tmdbId = ""
    var csfdId = ""
    /// `tags` celé, v původním pořadí — včetně tagů, které aplikace nezná.
    /// Klíče z `ThematicList.all` jsou tematické seznamy v Kodi doplňku.
    var tags: [String] = []

    // MARK: - Kolekce

    var translations: [Translation] = []
    var ratings: [RatingEntry] = []
    var cast: [CastEntry] = []

    // MARK: - Podtypy

    struct Translation: Identifiable, Equatable {
        var id = UUID()
        var lang = ""
        var title = ""
        var plot = ""
        var art: [ArtEntry] = []
        /// Původní slovník, aby neznámé klíče přežily uložení.
        var raw: [String: Any] = [:]

        static func == (l: Translation, r: Translation) -> Bool {
            l.id == r.id && l.lang == r.lang && l.title == r.title
                && l.plot == r.plot && l.art == r.art
        }
    }

    struct ArtEntry: Identifiable, Equatable {
        var id = UUID()
        var key = ""
        var url = ""
    }

    struct RatingEntry: Identifiable, Equatable {
        var id = UUID()
        var source = ""
        var rating = ""
        var votes = ""
    }

    struct CastEntry: Identifiable, Equatable {
        var id = UUID()
        var name = ""
        var role = ""
        var thumbnail = ""
        var order = ""
        var raw: [String: Any] = [:]

        static func == (l: CastEntry, r: CastEntry) -> Bool {
            l.id == r.id && l.name == r.name && l.role == r.role
                && l.thumbnail == r.thumbnail && l.order == r.order
        }
    }

    /// Klíče `art`, které se v dokumentech reálně objevují. Slouží jen jako
    /// nabídka při přidávání — zapsat jde libovolný.
    static let knownArtKeys = [
        "poster", "poster_textless", "fanart", "clearlogo", "logo", "banner",
        "thumb", "still", "landscape", "clearart", "discart",
    ]

    /// Zdroje hodnocení, které chodí ze `scc-api`.
    static let knownRatingSources = ["overall", "tmdb", "trakt", "imdb", "csfd"]

    // MARK: - Načtení ze surového dokumentu

    init() {}

    init(raw: [String: Any]) {
        let info = raw["info_labels"] as? [String: Any] ?? [:]

        id = Self.string(raw["_id"])
        type = MediaType(rawValue: Self.string(info["mediatype"])) ?? .unknown
        parentId = Self.optional(raw["parent_id"])
        rootParent = Self.optional(raw["root_parent"])
        childrenCount = Self.int(raw["children_count"])
        streamCount = Self.int((raw["available_streams"] as? [String: Any])?["count"])

        let inherited = raw["inherited"] as? [String: Any] ?? [:]
        inheritedStatus = Self.optional(inherited["status"])
        inheritedCountry = Self.list(inherited["country"]).joined(separator: ", ")
            .nilIfEmpty
        inheritedLanguage = Self.optional(inherited["original_language"])

        originaltitle = Self.string(info["originaltitle"])
        year = Self.string(info["year"])
        genre = Self.list(info["genre"]).joined(separator: ", ")
        mpaa = Self.string(info["mpaa"])
        status = Self.string(info["status"])
        premiered = Self.string(info["premiered"])
        firstAired = Self.string(info["first_aired"])
        airDate = Self.string(info["air_date"])
        aired = Self.string(info["aired"])
        durationSec = Self.string(info["duration"])
        season = Self.string(info["season"])
        episode = Self.string(info["episode"])
        director = Self.list(info["director"]).joined(separator: ", ")
        writer = Self.list(info["writer"]).joined(separator: ", ")

        country = Self.list(raw["country"]).joined(separator: ", ")
        originalLanguage = Self.string(raw["original_language"])

        let services = raw["services"] as? [String: Any] ?? [:]
        tmdbId = Self.string(services["tmdb"])
        csfdId = Self.string(services["csfd"])
        tags = Self.list(raw["tags"])

        translations = (raw["i18n_info_labels"] as? [[String: Any]] ?? []).map { entry in
            let artDict = entry["art"] as? [String: Any] ?? [:]
            return Translation(
                lang: Self.string(entry["lang"]),
                title: Self.string(entry["title"]),
                plot: Self.string(entry["plot"]),
                art: Self.sortedArtKeys(artDict).map {
                    ArtEntry(key: $0, url: Self.string(artDict[$0]))
                },
                raw: entry)
        }

        let ratingDict = raw["ratings"] as? [String: Any] ?? [:]
        ratings = Self.sortedRatingKeys(ratingDict).map { key in
            let value = ratingDict[key] as? [String: Any] ?? [:]
            return RatingEntry(
                source: key,
                rating: Self.string(value["rating"]),
                votes: Self.string(value["votes"]))
        }

        cast = (raw["cast"] as? [[String: Any]] ?? []).map { entry in
            CastEntry(
                name: Self.string(entry["name"]),
                role: Self.string(entry["role"]),
                thumbnail: Self.string(entry["thumbnail"]),
                order: Self.string(entry["order"]),
                raw: entry)
        }
    }

    // MARK: - Diff proti původnímu stavu

    /// Vrátí jen to, co se skutečně změnilo. `set` jde do `$set`,
    /// `unset` do `$unset` — vyprázdněné pole se maže, ne ukládá jako `""`.
    func changes(from original: MediaEditDocument) -> (set: [String: Any], unset: [String]) {
        var set: [String: Any] = [:]
        var unset: [String] = []

        func text(_ path: String, _ new: String, _ old: String) {
            guard new != old else { return }
            let trimmed = new.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { unset.append(path) } else { set[path] = trimmed }
        }

        func number(_ path: String, _ new: String, _ old: String) {
            guard new != old else { return }
            let trimmed = new.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { unset.append(path) }
            else if let value = Int(trimmed) { set[path] = value }
            // Nečíselný vstup se ignoruje — validaci hlídá `validationError`.
        }

        func list(_ path: String, _ new: String, _ old: String) {
            guard new != old else { return }
            let values = new.split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            if values.isEmpty { unset.append(path) } else { set[path] = values }
        }

        text("info_labels.originaltitle", originaltitle, original.originaltitle)
        number("info_labels.year", year, original.year)
        list("info_labels.genre", genre, original.genre)
        text("info_labels.mpaa", mpaa, original.mpaa)
        text("info_labels.status", status, original.status)
        text("info_labels.premiered", premiered, original.premiered)
        text("info_labels.first_aired", firstAired, original.firstAired)
        text("info_labels.air_date", airDate, original.airDate)
        text("info_labels.aired", aired, original.aired)
        number("info_labels.duration", durationSec, original.durationSec)
        number("info_labels.season", season, original.season)
        number("info_labels.episode", episode, original.episode)
        list("info_labels.director", director, original.director)
        list("info_labels.writer", writer, original.writer)

        list("country", country, original.country)
        text("original_language", originalLanguage, original.originalLanguage)
        text("services.tmdb", tmdbId, original.tmdbId)
        text("services.csfd", csfdId, original.csfdId)

        // Kolekce se posílají celé — viz poznámka u typu.
        // `tags` zůstává vždy pole (i prázdné), API a doplněk s ním tak počítají.
        if tags != original.tags {
            set["tags"] = tags
        }
        if translations != original.translations {
            set["i18n_info_labels"] = translations.compactMap(\.merged)
        }
        if ratings != original.ratings {
            set["ratings"] = Dictionary(
                uniqueKeysWithValues: ratings.compactMap(\.merged))
        }
        if cast != original.cast {
            set["cast"] = cast.compactMap(\.merged)
        }

        return (set, unset)
    }

    /// Vrátí popis první nesrovnalosti, kvůli které nemá cenu ukládat.
    var validationError: String? {
        for (label, value) in [("Rok", year), ("Délka", durationSec),
                               ("Sezóna", season), ("Epizoda", episode)] {
            let trimmed = value.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty, Int(trimmed) == nil {
                return "„\(label)“ musí být celé číslo."
            }
        }
        for entry in ratings {
            if entry.source.trimmingCharacters(in: .whitespaces).isEmpty {
                return "Hodnocení musí mít vyplněný zdroj."
            }
            let r = entry.rating.trimmingCharacters(in: .whitespaces)
            if !r.isEmpty, Double(r.replacingOccurrences(of: ",", with: ".")) == nil {
                return "Hodnocení „\(entry.source)“ není číslo."
            }
        }
        if translations.contains(where: { $0.lang.trimmingCharacters(in: .whitespaces).isEmpty }) {
            return "Každý překlad musí mít kód jazyka (např. cs, sk, en)."
        }
        return nil
    }

    // MARK: - Které sekce dávají u kterého typu smysl

    var showsSeason: Bool { type == .season || type == .episode }
    var showsEpisode: Bool { type == .episode }
    /// Stav seriálu (`Returning Series`, `Ended`) drží seriál. Sezóna
    /// a epizoda ho dostávají přes `inherited.status`, takže se needituje.
    var showsStatus: Bool { type == .tvshow }
    var showsChildren: Bool { type == .tvshow || type == .season }

    /// Stopáž nese film a epizoda. Seriál ani sezóna vlastní délku nemají.
    var showsLength: Bool { type == .movie || type == .episode }

    /// Žánry a věkové hodnocení drží film nebo seriál. Sezóna a epizoda je
    /// dědí, takže by se tu jen duplikovaly.
    var showsClassification: Bool { type == .movie || type == .tvshow }

    /// Země a jazyk drží film nebo seriál. Sezóna a epizoda je dědí,
    /// přepsat se mají nahoře.
    var showsOrigin: Bool { type == .movie || type == .tvshow }

    /// Štáb se plní u filmu a epizody; sezóna ani seriál ho v dokumentech
    /// obvykle nemají.
    var showsCrew: Bool { type == .movie || type == .episode }

    /// Z data vydání má smysl jen to, které se u daného typu skutečně plní —
    /// `premiered` u filmu, `first_aired` u seriálu, `aired` u epizody.
    /// Ostatní tři pole zůstávají v dokumentu netknutá.
    var dateFields: [DateField] {
        switch type {
        case .movie:   return [DateField(path: "premiered")]
        case .tvshow:  return [DateField(path: "first_aired")]
        // Sezóna vlastní datum nemá — nese ho seriál a jednotlivé epizody.
        case .season:  return []
        case .episode: return [DateField(path: "air_date")]
        case .unknown: return ["premiered", "first_aired", "air_date", "aired"].map { DateField(path: $0) }
        }
    }

    /// Tuple by stačil, ale `ForEach` potřebuje `Identifiable` — na prvky
    /// tuplu se v Swiftu keypath udělat nedá.
    struct DateField: Identifiable, Hashable {
        var path: String
        var id: String { path }
    }

    /// Přístup k datovým polím podle cesty — formulář je vykresluje ze seznamu
    /// `dateFields`, takže potřebuje binding, který se dá vyrobit za běhu.
    subscript(dateField path: String) -> String {
        get {
            switch path {
            case "premiered": return premiered
            case "first_aired": return firstAired
            case "air_date": return airDate
            case "aired": return aired
            default: return ""
            }
        }
        set {
            switch path {
            case "premiered": premiered = newValue
            case "first_aired": firstAired = newValue
            case "air_date": airDate = newValue
            case "aired": aired = newValue
            default: break
            }
        }
    }

    // MARK: - Převody

    private static func string(_ any: Any?) -> String {
        optional(any) ?? ""
    }

    /// Mongo vrací čísla i stringy podle toho, odkud dokument přišel —
    /// stejná tolerance jako ve `FlexString`.
    private static func optional(_ any: Any?) -> String? {
        switch any {
        case let s as String: return s.isEmpty ? nil : s
        case let i as Int: return String(i)
        case let d as Double: return d == d.rounded() ? String(Int(d)) : String(d)
        case let n as NSNumber: return n.stringValue
        default: return nil
        }
    }

    private static func int(_ any: Any?) -> Int? {
        optional(any).flatMap(Int.init)
    }

    private static func list(_ any: Any?) -> [String] {
        switch any {
        case let a as [Any]: return a.compactMap(optional)
        case let s as String: return s.isEmpty ? [] : [s]
        default: return []
        }
    }

    /// Známé klíče napřed v pevném pořadí, zbytek abecedně — ať formulář
    /// nepřeskakuje mezi načteními.
    private static func sortedArtKeys(_ dict: [String: Any]) -> [String] {
        let known = knownArtKeys.filter { dict[$0] != nil }
        let rest = dict.keys.filter { !knownArtKeys.contains($0) }.sorted()
        return known + rest
    }

    private static func sortedRatingKeys(_ dict: [String: Any]) -> [String] {
        let known = knownRatingSources.filter { dict[$0] != nil }
        let rest = dict.keys.filter { !knownRatingSources.contains($0) }.sorted()
        return known + rest
    }
}

// MARK: - Skládání zpět do dokumentu

extension MediaEditDocument.Translation {
    /// Původní slovník + přepsané hodnoty. `nil` u překladu bez jazyka —
    /// takový záznam by v dokumentu jen překážel.
    var merged: [String: Any]? {
        let language = lang.trimmingCharacters(in: .whitespaces).lowercased()
        guard !language.isEmpty else { return nil }

        var out = raw
        out["lang"] = language
        assign(&out, "title", title)
        assign(&out, "plot", plot)

        var artOut: [String: Any] = [:]
        for entry in art {
            let key = entry.key.trimmingCharacters(in: .whitespaces)
            let url = entry.url.trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty, !url.isEmpty else { continue }
            artOut[key] = url
        }
        if artOut.isEmpty { out.removeValue(forKey: "art") } else { out["art"] = artOut }

        return out
    }

    private func assign(_ dict: inout [String: Any], _ key: String, _ value: String) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { dict.removeValue(forKey: key) } else { dict[key] = trimmed }
    }
}

extension MediaEditDocument.RatingEntry {
    var merged: (String, [String: Any])? {
        let key = source.trimmingCharacters(in: .whitespaces).lowercased()
        guard !key.isEmpty else { return nil }
        var value: [String: Any] = [:]
        let r = rating.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        if let number = Double(r) { value["rating"] = number }
        if let v = Int(votes.trimmingCharacters(in: .whitespaces)) { value["votes"] = v }
        guard !value.isEmpty else { return nil }
        return (key, value)
    }
}

extension MediaEditDocument.CastEntry {
    var merged: [String: Any]? {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { return nil }

        var out = raw
        out["name"] = trimmedName
        for (key, value) in [("role", role), ("thumbnail", thumbnail)] {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { out.removeValue(forKey: key) } else { out[key] = trimmed }
        }
        if let order = Int(order.trimmingCharacters(in: .whitespaces)) {
            out["order"] = order
        } else {
            out.removeValue(forKey: "order")
        }
        return out
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

// MARK: - Tematické seznamy

/// Tematické seznamy Kodi doplňku (Pohádky, Zlatý fond, Vánoce…). Film nebo
/// seriál do seznamu patří, když má klíč v `media.tags`. Klíče musí sedět
/// s doplňkem (THEMATIC_LIST / SEASONAL_EVENT) i s `admin/tags.py` v API.
struct ThematicList: Identifiable, Hashable {
    let key: String
    let label: String
    let symbol: String
    var id: String { key }

    static let all: [ThematicList] = [
        .init(key: "fairy_tales", label: "Pohádky", symbol: "wand.and.stars"),
        .init(key: "golden_fund_cz_sk", label: "Zlatý fond", symbol: "rosette"),
        .init(key: "cz_sk", label: "České a slovenské", symbol: "house"),
        .init(key: "club", label: "Filmový klub", symbol: "film.stack"),
        .init(key: "religious", label: "Náboženské", symbol: "building.columns"),
        .init(key: "christmas", label: "Vánoce", symbol: "gift"),
        .init(key: "winter", label: "Zima", symbol: "snowflake"),
        .init(key: "spring_holiday", label: "Jarní prázdniny", symbol: "figure.skiing.downhill"),
        .init(key: "valentine", label: "Valentýn", symbol: "heart"),
        .init(key: "iwd", label: "MDŽ", symbol: "figure.dress.line.vertical.figure"),
        .init(key: "spring", label: "Jaro", symbol: "leaf"),
        .init(key: "easter", label: "Velikonoce", symbol: "oval.portrait"),
        .init(key: "summer", label: "Léto", symbol: "sun.max"),
        .init(key: "autumn", label: "Podzim", symbol: "wind"),
        .init(key: "pride_month", label: "Pride", symbol: "rainbow"),
        .init(key: "disney", label: "Disney", symbol: "sparkles"),
    ]
}
