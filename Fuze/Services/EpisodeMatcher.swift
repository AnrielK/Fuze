import Foundation

/// Hledání stejného vydání (release) pro další díly řady podle názvu souboru.
///
/// Z názvu uloženého souboru (`Serial.S01E03.Nazev.Dilu.1080p.WEB-DL.CZ-GRUPA.mkv`) se vezme
/// označení dílu, část před ním (název seriálu) a „vydání“ za ním (rozlišení, zdroj, kodek,
/// jazyk, skupina). Soubor jiného dílu se bere jen když má stejný název seriálu, stejnou řadu,
/// stejné rozlišení a skupinu a podobné vydání. Název dílu se liší, proto se neporovnává.
/// Čistý Foundation kód (testy v Tests/LogicTests).
enum EpisodeMatcher {
    /// Zápis označení dílu v názvu souboru.
    enum Style: Equatable {
        /// `S01E03`, `s1e3`, `S01.E03`
        case sxe(upper: Bool, seasonWidth: Int, episodeWidth: Int, separator: String)
        /// `1x03`
        case cross(seasonWidth: Int, episodeWidth: Int)
    }

    struct Token: Equatable {
        let season: Int
        let episode: Int
        let range: Range<String.Index>
        let style: Style
    }

    /// Co se z názvu porovnává.
    struct Signature: Equatable {
        let name: String
        let season: Int
        let episode: Int
        let style: Style
        /// Slova před označením dílu (název seriálu).
        let prefix: [String]
        /// Slova vydání za označením dílu (bez názvu dílu).
        let release: Set<String>
        let resolution: String?
        let group: String?
        let ext: String?
    }

    // MARK: Označení dílu

    private static let sxe = try! NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9])([Ss])(\d{1,2})([ ._-]?)[Ee](\d{1,3})(?![0-9])"#)
    private static let cross = try! NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9])(\d{1,2})[xX](\d{2,3})(?![0-9])"#)

    static func token(in name: String) -> Token? {
        let whole = NSRange(name.startIndex..., in: name)
        if let m = sxe.firstMatch(in: name, range: whole),
           let all = Range(m.range, in: name), let s = Range(m.range(at: 2), in: name),
           let sep = Range(m.range(at: 3), in: name), let e = Range(m.range(at: 4), in: name),
           let letter = Range(m.range(at: 1), in: name),
           let season = Int(name[s]), let episode = Int(name[e]) {
            return Token(season: season, episode: episode, range: all,
                         style: .sxe(upper: name[letter] == "S", seasonWidth: name[s].count,
                                     episodeWidth: name[e].count, separator: String(name[sep])))
        }
        if let m = cross.firstMatch(in: name, range: whole),
           let all = Range(m.range, in: name), let s = Range(m.range(at: 1), in: name),
           let e = Range(m.range(at: 2), in: name), let season = Int(name[s]), let episode = Int(name[e]) {
            return Token(season: season, episode: episode, range: all,
                         style: .cross(seasonWidth: name[s].count, episodeWidth: name[e].count))
        }
        return nil
    }

    /// Označení dílu ve stejném zápisu (`S01E03` → `S01E04`).
    static func format(_ style: Style, season: Int, episode: Int) -> String {
        func pad(_ n: Int, _ width: Int) -> String {
            let s = String(n)
            return s.count >= width ? s : String(repeating: "0", count: width - s.count) + s
        }
        switch style {
        case let .sxe(upper, sw, ew, separator):
            return (upper ? "S" : "s") + pad(season, sw) + separator + (upper ? "E" : "e") + pad(episode, ew)
        case let .cross(sw, ew):
            return pad(season, sw) + "x" + pad(episode, ew)
        }
    }

    // MARK: Podpis názvu

    /// Slova, která popisují vydání (ne název dílu).
    private static let releaseWords: Set<String> = [
        "web", "webdl", "dl", "webrip", "bluray", "bdrip", "brrip", "bd", "remux", "hdtv", "hdrip", "dvdrip", "dvd",
        "amzn", "nf", "dsnp", "hmax", "atvp", "skst", "max", "pmtp", "hulu", "ivy", "voyo", "ct",
        "x264", "x265", "h264", "h265", "hevc", "avc", "av1", "xvid", "10bit", "8bit",
        "hdr", "hdr10", "dv", "dovi", "sdr", "atmos", "truehd", "dts", "ddp", "dd", "ddp5", "dd5", "aac", "ac3", "eac3",
        "cz", "cze", "ces", "czech", "sk", "slo", "en", "eng", "english", "multi", "dual", "dabing", "dab",
        "titulky", "tit", "subs", "sub", "proper", "repack", "internal", "extended",
    ]
    private static let resolutions: Set<String> = ["2160p", "1080p", "1080i", "720p", "576p", "480p", "4k", "uhd"]

    static func words(_ text: Substring) -> [String] {
        text.lowercased()
            .folding(options: .diacriticInsensitive, locale: nil)
            .split { !$0.isLetter && !$0.isNumber }
            .map(String.init)
    }

    static func signature(_ name: String) -> Signature? {
        var stem = Substring(name)
        var ext: String?
        if let dot = name.lastIndex(of: "."), name.distance(from: dot, to: name.endIndex) <= 5,
           name[name.index(after: dot)...].allSatisfy({ $0.isLetter || $0.isNumber }),
           name.index(after: dot) < name.endIndex {
            ext = name[name.index(after: dot)...].lowercased()
            stem = name[..<dot]
        }
        let text = String(stem)
        guard let token = token(in: text) else { return nil }
        let before = words(text[..<token.range.lowerBound])
        let after = words(text[token.range.upperBound...])
        var group: String?
        if let dash = text.lastIndex(of: "-") {
            let tail = text[text.index(after: dash)...]
            if !tail.isEmpty, tail.count <= 15, tail.allSatisfy({ $0.isLetter || $0.isNumber }),
               !resolutions.contains(tail.lowercased()), !releaseWords.contains(tail.lowercased()) {
                group = tail.lowercased()
            }
        }
        let resolution = after.first { resolutions.contains($0) }
        var release = Set(after.filter { releaseWords.contains($0) })
        if let group { release.insert("@" + group) }
        return Signature(name: name, season: token.season, episode: token.episode, style: token.style,
                         prefix: before, release: release, resolution: resolution, group: group, ext: ext)
    }

    // MARK: Porovnání

    /// Dotaz na hledání stejného vydání pro jiný díl: název seriálu + označení dílu.
    /// Když název souboru seriál neobsahuje, použije se `fallbackTitle`.
    static func searchQuery(_ source: Signature, episode: Int, fallbackTitle: String? = nil) -> String {
        let code = format(source.style, season: source.season, episode: episode)
        let title = source.prefix.isEmpty ? (fallbackTitle ?? "") : source.prefix.joined(separator: " ")
        return (title + " " + code).trimmingCharacters(in: .whitespaces)
    }

    /// Skóre shody kandidáta se zdrojem pro díl `episode` (0–1), nebo nil = není to stejné vydání.
    static func score(_ candidate: String, source: Signature, episode: Int) -> Double? {
        guard let c = signature(candidate), c.season == source.season, c.episode == episode,
              c.prefix == source.prefix else { return nil }
        if let ext = source.ext, let other = c.ext, ext != other { return nil }
        if let resolution = source.resolution, c.resolution != resolution { return nil }
        if let group = source.group, c.group != group { return nil }
        let union = source.release.union(c.release)
        let jaccard = union.isEmpty ? 1 : Double(source.release.intersection(c.release).count) / Double(union.count)
        return jaccard >= 0.6 ? jaccard : nil
    }

    /// Velikost dílu stejného vydání bývá podobná (díly mají podobnou délku).
    static func sizeFits(_ size: Int64?, source: Int64?) -> Bool {
        guard let size, let source, source > 0, size > 0 else { return true }
        let ratio = Double(size) / Double(source)
        return ratio >= 0.4 && ratio <= 2.5
    }
}
