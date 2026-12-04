import Foundation

/// Jeden titulek s časem zobrazení.
struct SubtitleCue: Equatable, Sendable {
    let text: String
    let start: Double
    let end: Double
}

/// Úprava textu titulků před překladem a po něm. Jen Foundation, aby šlo testovat mimo aplikaci.
enum SubtitleText {
    // MARK: Normalizace

    /// Text titulku bez formátování (HTML značky, styly ASS), s oříznutými řádky a bez prázdných řádků.
    /// Stejně se upraví text z mpv (`sub-text`) i ze souboru, takže slouží i jako klíč překladu.
    static func normalize(_ text: String) -> String {
        var value = text
            .replacingOccurrences(of: "\\N", with: "\n")
            .replacingOccurrences(of: "\\n", with: "\n")
            .replacingOccurrences(of: "\\h", with: " ")
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        value = value.replacingOccurrences(of: #"\{[^}]*\}"#, with: "", options: .regularExpression)
        value = value.replacingOccurrences(of: #"</?[A-Za-z][^>]*>"#, with: "", options: .regularExpression)
        for (entity, character) in entities { value = value.replacingOccurrences(of: entity, with: character) }
        return value.split(whereSeparator: \.isNewline)
            .map { $0.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\u{00A0}" }).joined(separator: " ") }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }

    private static let entities = [("&nbsp;", " "), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""),
                                   ("&#39;", "'"), ("&apos;", "'"), ("&amp;", "&")]

    static func flatten(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: " ")
    }

    static func hasLetters(_ text: String) -> Bool { text.contains(where: \.isLetter) }

    /// Text paketu titulků z videa bez formátování: u ASS za osmou čárkou (ReadOrder, Layer, Style,
    /// Name, okraje, Effect), bez {\značek}; u SRT bez HTML značek.
    static func packetText(_ packet: String, ass: Bool) -> String {
        var text = packet
        if ass {
            let fields = text.split(separator: ",", maxSplits: 8, omittingEmptySubsequences: false)
            if fields.count == 9 { text = String(fields[8]) }
            text = text.replacingOccurrences(of: #"\{[^}]*\}"#, with: "", options: .regularExpression)
            text = text.replacingOccurrences(of: "\\N", with: "\n").replacingOccurrences(of: "\\n", with: "\n")
                .replacingOccurrences(of: "\\h", with: " ")
        }
        text = text.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Volné porovnání textu titulku (jen písmena a číslice, malými): titulky z mezipaměti
    /// a z přehrávače se můžou lišit formátováním.
    static func looseKey(_ text: String) -> String {
        String(text.lowercased().filter { $0.isLetter || $0.isNumber })
    }

    /// Řádek celý velkými písmeny (titulky pro neslyšící, křik).
    static func isAllCaps(_ text: String) -> Bool {
        let letters = text.filter(\.isLetter)
        return letters.count >= 2 && !letters.contains(where: \.isLowercase)
    }

    /// VERZÁLKY na běžný text: malá písmena, velké na začátku věty a samostatné „I“.
    /// Model se učil na běžném textu, na verzálkách si vymýšlí.
    static func sentenceCase(_ text: String) -> String {
        var result = ""
        var capitalize = true
        for character in text.lowercased() {
            if capitalize, character.isLetter {
                result += character.uppercased()
                capitalize = false
            } else {
                result.append(character)
            }
            if ".!?…".contains(character) { capitalize = true }
        }
        return result.replacingOccurrences(of: #"\bi\b"#, with: "I", options: .regularExpression)
    }

    /// Velké první písmeno překladu, když ho má originál. Překlad navazující na předchozí repliku
    /// model píše jako pokračování textu, takže někdy začne malým („odpustíte mi?“).
    static func matchCapitalization(_ translation: String, to source: String) -> String {
        guard let sourceFirst = source.first(where: \.isLetter), sourceFirst.isUppercase,
              let index = translation.firstIndex(where: \.isLetter), translation[index].isLowercase else { return translation }
        return translation.replacingCharacters(in: index...index, with: translation[index].uppercased())
    }

    /// Zacyklený nebo nesmyslný výstup modelu („. . . . .“, opakování, bez písmen, mnohem delší než originál).
    static func looksBroken(_ translation: String, source: String) -> Bool {
        if hasLetters(source), !hasLetters(translation) { return true }
        if translation.count > source.count * 3 + 20 { return true }
        // Stejné slovo nebo znak čtyřikrát za sebou.
        var previous = ""
        var run = 0
        for word in translation.lowercased().split(separator: " ") {
            run = word == previous ? run + 1 : 1
            previous = String(word)
            if run >= 4 { return true }
        }
        return false
    }

    /// Překlad s kontextem začíná zbytkem předchozí repliky („Get my ship ready.“ → „… Ona… připravte
    /// mou loď.“): výpustka na začátku, i když ji originál nemá.
    static func leaksContext(_ translation: String, source: String) -> Bool {
        func startsWithEllipsis(_ text: String) -> Bool {
            let trimmed = text.trimmingCharacters(in: .whitespaces).drop { "-–—\"„“".contains($0) }
                .trimmingCharacters(in: .whitespaces)
            return trimmed.hasPrefix("...") || trimmed.hasPrefix("…")
        }
        return startsWithEllipsis(translation) && !startsWithEllipsis(source)
    }

    /// Pojistka, když všechny varianty překladu začínají zbytkem předchozí repliky: „… Ona… připravte
    /// mou loď.“ → „Připravte mou loď.“ (výpustka a krátký úsek do další výpustky pryč).
    static func trimLeakedStart(_ translation: String, source: String) -> String {
        guard leaksContext(translation, source: source) else { return translation }
        var rest = Substring(translation.trimmingCharacters(in: .whitespaces))
        func dropEllipsis() {
            rest = rest.drop { ".… ".contains($0) }
        }
        dropEllipsis()
        // Krátký úsek (nejvýš tři slova) ukončený další výpustkou je taky zbytek.
        if let range = rest.range(of: #"^[^.…?!]{1,30}?(\.\.\.|…)"#, options: .regularExpression),
           rest[range].split(separator: " ").count <= 3, rest[range.upperBound...].contains(where: \.isLetter) {
            rest = rest[range.upperBound...]
            dropEllipsis()
        }
        guard rest.contains(where: \.isLetter) else { return translation }
        var text = String(rest)
        if source.first(where: \.isLetter)?.isUppercase == true, let first = text.first {
            text = first.uppercased() + text.dropFirst()
        }
        return text
    }

    /// Počet vět podle koncové interpunkce („Come. Stand.“ = 2). Výpustka na začátku repliky
    /// („...he's“) se nepočítá, výpustka na konci ano.
    static func sentenceCount(_ text: String) -> Int {
        text.matches(of: #/[.!?…]+(?=\s|$|["“”»])/#).filter { match in
            match.range.lowerBound != text.startIndex
                && text[..<match.range.lowerBound].contains(where: \.isLetter)
        }.count
    }

    /// Model občas vynechá mezeru za čárkou („Hectore,Paříži,mladí“); čísla („3,5“) zůstanou.
    static func fixSpacing(_ text: String) -> String {
        text.replacing(#/([,;])(?=\p{L})/#) { "\($0.1) " }
    }

    /// Replika oslovuje skupinu („Princes of Troy, …“, „you two“, „all of you“): česky pak
    /// množné číslo („vás“), ne „tě“.
    static func addressesGroup(_ text: String) -> Bool {
        let lower = text.lowercased()
        if lower.contains(#/\b(you|ye) (all|two|three|both|guys|people|men|boys|girls|lot|lads|ladies|gentlemen)\b/#)
            || lower.contains(#/\b(all|both|each|every one|some|none|any|most|many) of you\b|\by'all\b|\byou-all\b/#) {
            return true
        }
        // Oslovení množným číslem na začátku věty nebo na konci za čárkou („Hector, Paris, young princes, come.“).
        let group = #"(princes|lords|my lords|gentlemen|ladies|ladies and gentlemen|men|boys|girls|guys|friends|brothers|sisters|soldiers|warriors|children|kids|everyone|everybody|people|folks|comrades|citizens|fellas|lads|sirs|elders|myrmidons|greeks|trojans|spartans|brethren|captains|knights|my friends|my brothers|my children|my sons|my lady and lords)"#
        let leading = "(^|[.!?…]\\s+|,\\s*)(young |dear |noble |brave |good |my )?" + group + "( of [a-z ]+)?\\s*[,!.]"
        let trailing = ",\\s*(my |dear |young )?" + group + "\\s*[.!?…]"
        return lower.range(of: leading, options: .regularExpression) != nil
            || lower.range(of: trailing, options: .regularExpression) != nil
    }

    /// „Yes.“ → „Ano, ano.“: model jednoslovnou repliku rád zdvojí. Zdvojené slovo se zkrátí,
    /// interpunkce podle originálu.
    static func collapseEcho(_ translation: String, source: String) -> String {
        let sourceWords = source.split(separator: " ")
        guard sourceWords.count == 1,
              let match = translation.wholeMatch(of: #/(\p{L}+)[,!]?\s+(\p{L}+)([.!?…]*)/#),
              match.1.lowercased() == match.2.lowercased(),
              source.lowercased().filter(\.isLetter) != String(match.1).lowercased() + String(match.2).lowercased()
        else { return translation }
        let punctuation = String(source.reversed().prefix { ".!?…".contains($0) }.reversed())
        return String(match.1) + (punctuation.isEmpty ? String(match.3) : punctuation)
    }

    // MARK: Rozdělení na části k překladu

    /// Část titulku: buď se překládá, nebo zůstává, jak je (pomlčka dialogu, závorky, jméno mluvčího, ♪).
    enum Piece: Equatable, Sendable {
        case literal(String)
        case translate(String)
    }

    /// Plán překladu jednoho titulku.
    struct Plan: Equatable, Sendable {
        let pieces: [Piece]

        /// Texty k překladu v pořadí.
        var sources: [String] {
            pieces.compactMap { piece -> String? in
                if case .translate(let text) = piece { return text }
                return nil
            }
        }

        /// Celý titulek je jedna souvislá věta bez dialogu, závorek a značek; jen takový se smí
        /// spojit s dalšími titulky do jedné věty.
        var isPlain: Bool {
            if pieces.count == 1, case .translate = pieces[0] { return true }
            return false
        }

        /// Složí výsledek: přeložené části v pořadí `sources`, ostatní beze změny.
        func assemble(_ translations: [String]) -> String {
            var iterator = translations.makeIterator()
            var result = ""
            for piece in pieces {
                switch piece {
                case .literal(let text): result += text
                case .translate(let text): result += iterator.next() ?? text
                }
            }
            return result
        }
    }

    static func plan(_ raw: String) -> Plan {
        let text = normalize(raw)
        let lines = text.split(whereSeparator: \.isNewline).map(String.init)
        // Dialog: další řádek začíná pomlčkou (první mluvčí ji někdy nemá).
        if lines.count > 1, lines.dropFirst().contains(where: isDialogLine) {
            var pieces: [Piece] = []
            for (index, line) in lines.enumerated() {
                if index > 0 { pieces.append(.literal("\n")) }
                if let dash = dialogPrefix(line) {
                    pieces.append(.literal(dash))
                    pieces += unit(String(line.dropFirst(dash.count)))
                } else {
                    pieces += unit(line)
                }
            }
            return Plan(pieces: merge(pieces))
        }
        return Plan(pieces: merge(unit(flatten(text))))
    }

    static func isDialogLine(_ line: String) -> Bool { dialogPrefix(line) != nil }

    /// Pomlčka na začátku řádku i s mezerou za ní („- “, „-“, „– “).
    private static func dialogPrefix(_ line: String) -> String? {
        guard let first = line.first, "-–—".contains(first) else { return nil }
        let rest = line.dropFirst()
        // „--“ nebo „-5 °C“ nejsou dialog.
        guard let next = rest.first, next == " " || next.isLetter || "\"'„“¿¡".contains(next) else { return nil }
        let spaces = rest.prefix { $0 == " " }
        return String(first) + spaces
    }

    /// Jedna replika: jméno mluvčího, hudba a závorky zůstanou, text mezi nimi se přeloží.
    private static func unit(_ text: String) -> [Piece] {
        var rest = Substring(text)
        var head: [Piece] = []
        var tail: [Piece] = []
        // Hudba: ♪ text ♪
        let notes = Set<Character>(["♪", "♫", "#"])
        let leading = rest.prefix { notes.contains($0) || $0 == " " }
        if leading.contains(where: { notes.contains($0) }) {
            head.append(.literal(String(leading)))
            rest = rest.dropFirst(leading.count)
        }
        let trailing = String(rest.reversed().prefix { notes.contains($0) || $0 == " " }.reversed())
        if trailing.contains(where: { notes.contains($0) }) {
            tail.insert(.literal(trailing), at: 0)
            rest = rest.dropLast(trailing.count)
        }
        // Jméno mluvčího velkými písmeny: „JOHN:“, „MAN 2:“.
        if let match = rest.range(of: #"^[A-Z][A-Z0-9 .'’\-]{0,24}:\s+"#, options: .regularExpression),
           !rest[match].contains(where: \.isLowercase) {
            head.append(.literal(String(rest[match])))
            rest = rest[match.upperBound...]
        }
        return head + brackets(String(rest)) + tail
    }

    /// Popis zvuků v závorkách se přeloží zvlášť a závorky zůstanou.
    private static func brackets(_ text: String) -> [Piece] {
        var pieces: [Piece] = []
        var rest = Substring(text)
        while let range = rest.range(of: #"[\[(][^\])]*[\])]"#, options: .regularExpression) {
            pieces += plain(String(rest[..<range.lowerBound]))
            let inner = rest[range].dropFirst().dropLast()
            pieces.append(.literal(String(rest[range].first!)))
            pieces += plain(String(inner))
            pieces.append(.literal(String(rest[range].last!)))
            rest = rest[range.upperBound...]
        }
        return pieces + plain(String(rest))
    }

    /// Text k překladu; mezery na okrajích a texty bez písmen zůstanou beze změny.
    private static func plain(_ text: String) -> [Piece] {
        guard !text.isEmpty else { return [] }
        let core = text.trimmingCharacters(in: .whitespaces)
        guard hasLetters(core) else { return [.literal(text)] }
        let leading = String(text.prefix { $0 == " " })
        let trailing = String(text.reversed().prefix { $0 == " " })
        var pieces: [Piece] = []
        if !leading.isEmpty { pieces.append(.literal(leading)) }
        pieces.append(.translate(isAllCaps(core) ? sentenceCase(core) : core))
        if !trailing.isEmpty { pieces.append(.literal(trailing)) }
        return pieces
    }

    /// Sousední doslovné části se spojí.
    private static func merge(_ pieces: [Piece]) -> [Piece] {
        var result: [Piece] = []
        for piece in pieces {
            if case .literal(let text) = piece, case .literal(let previous)? = result.last {
                result[result.count - 1] = .literal(previous + text)
            } else if case .literal(let text) = piece, text.isEmpty {
                continue
            } else {
                result.append(piece)
            }
        }
        return result
    }
}

/// Skládání vět rozdělených do více titulků a rozdělení překladu zpátky.
enum SubtitleGrouping {
    /// Řádek končí větou (tečka, otazník, vykřičník, tři tečky, uvozovky za nimi, hudba).
    static func endsSentence(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"'”’»)]}"))
        guard let last = trimmed.last else { return true }
        return ".?!…♪".contains(last)
    }

    /// Další skupina řádků k překladu, nebo nil, když se má počkat na pokračování věty.
    /// - `complete`: seznam je celý soubor, na další titulky se nečeká.
    /// - `from`: hledá se od tohoto času (předpřeklad začíná u aktuální pozice, pak zbytek).
    static func nextGroup(_ lines: [SubtitleCue], time: Double, isDone: (String) -> Bool,
                          complete: Bool = false, from: Double? = nil) -> [SubtitleCue]? {
        let sorted = lines.sorted { $0.start < $1.start }
        let startIndex = from.flatMap { time in sorted.firstIndex { $0.end >= time } } ?? 0
        guard let first = sorted[startIndex...].firstIndex(where: { !isDone($0.text) })
                ?? sorted[..<startIndex].firstIndex(where: { !isDone($0.text) }) else { return nil }
        var group = [sorted[first]]
        var index = first
        // Spojují se jen obyčejné věty; dialog, závorky nebo jméno mluvčího se překládají samostatně.
        guard SubtitleText.plan(sorted[first].text).isPlain else { return group }
        while !endsSentence(group.last!.text), group.count < 4, index + 1 < sorted.count,
              sorted[index + 1].start - group.last!.end < 2,
              SubtitleText.plan(sorted[index + 1].text).isPlain {
            index += 1
            group.append(sorted[index])
        }
        // Věta zatím nemá konec a další titulek ještě nepřišel: počká se, dokud je čas.
        if !complete, !endsSentence(group.last!.text), index == sorted.count - 1, group.count < 4,
           group[0].start - time > 2 {
            return nil
        }
        return group
    }

    /// Rozdělí překlad na tolik částí, kolik bylo titulků, podle délky originálů;
    /// hranice se posune na čárku nebo jiné interpunkční znaménko, je-li poblíž.
    static func split(_ translation: String, like sources: [String]) -> [String] {
        guard sources.count > 1 else { return [translation] }
        let words = translation.split(separator: " ").map(String.init)
        guard words.count >= sources.count else {
            return [translation] + Array(repeating: "", count: sources.count - 1)
        }
        let weights = sources.map { Double(max($0.count, 1)) }
        let total = weights.reduce(0, +)
        var result: [String] = []
        var start = 0
        var cumulative = 0.0
        for (k, weight) in weights.enumerated() {
            if k == weights.count - 1 {
                result.append(words[start...].joined(separator: " "))
                break
            }
            cumulative += weight
            let remainingParts = weights.count - k - 1
            var cut = Int((Double(words.count) * cumulative / total).rounded())
            cut = min(max(cut, start + 1), words.count - remainingParts)
            // Hledá interpunkci do dvou slov od odhadu.
            let window = max(start + 1, cut - 2)...min(words.count - remainingParts, cut + 2)
            if let punctuated = window.filter({ isBreak(words[$0 - 1]) }).min(by: { abs($0 - cut) < abs($1 - cut) }) {
                cut = punctuated
            }
            result.append(words[start..<cut].joined(separator: " "))
            start = cut
        }
        return result
    }

    private static func isBreak(_ word: String) -> Bool {
        guard let last = word.last else { return false }
        return ",;:–—-.?!…".contains(last)
    }

    /// Přeloží skupinu titulků a vrátí překlad pro každý z nich, nebo nil, když překlad selhal.
    /// Víc titulků = jedna věta (přeloží se vcelku a rozdělí); jeden titulek se přeloží podle plánu
    /// (každá replika dialogu, závorka a text zvlášť). `translate` dostává jen texty k překladu.
    static func translate(_ group: [SubtitleCue],
                          using translate: (String) async throws -> String) async -> [String]? {
        if group.count > 1 {
            let sources = group.map { SubtitleText.plan($0.text).sources.joined(separator: " ") }
            guard let result = try? await translate(sources.joined(separator: " ")) else { return nil }
            return zip(split(result, like: sources), sources).map { SubtitleText.trimLeakedStart($0, source: $1) }
        }
        let plan = SubtitleText.plan(group[0].text)
        // Nic k překladu (♪, jen čísla): titulek zůstane, jak je.
        guard !plan.sources.isEmpty else { return [group[0].text] }
        var parts: [String] = []
        for source in plan.sources {
            guard let part = try? await translate(source) else { return nil }
            parts.append(SubtitleText.trimLeakedStart(part, source: source))
        }
        return [plan.assemble(parts)]
    }
}
