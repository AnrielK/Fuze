import Foundation

/// Vlastní slovníček náhrad v přeloženém textu (Nastavení → Titulky → Jazyk a překlad titulků).
/// Opraví opakované chyby překladu, které pravidla ani model neopraví („Šla jsem, jedla“ →
/// „Chodila jsem, jedla“). Hledá se celá fráze bez ohledu na velikost písmen, jen celá slova;
/// mezery a zalomení řádků v titulku se berou jako jedna mezera. Velké první písmeno zůstane.
struct GlossaryEntry: Codable, Hashable, Identifiable, Sendable {
    var id = UUID()
    var find: String
    var replace: String
}

struct Glossary: Sendable {
    static let key = "translationGlossary"

    let entries: [GlossaryEntry]
    private let patterns: [(NSRegularExpression, String)]

    init(entries: [GlossaryEntry]) {
        self.entries = entries
        patterns = entries.compactMap { entry in
            let words = entry.find.split(whereSeparator: \.isWhitespace).map { NSRegularExpression.escapedPattern(for: String($0)) }
            guard !words.isEmpty else { return nil }
            // Hranice slova jen tam, kde fráze začíná nebo končí písmenem či číslicí („Ano?“ se najde i na konci).
            let first = entry.find.trimmingCharacters(in: .whitespaces).first
            let last = entry.find.trimmingCharacters(in: .whitespaces).last
            let start = first.map { $0.isLetter || $0.isNumber } == true ? #"(?<![\p{L}\p{N}])"# : ""
            let end = last.map { $0.isLetter || $0.isNumber } == true ? #"(?![\p{L}\p{N}])"# : ""
            let pattern = start + words.joined(separator: #"\s+"#) + end
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
            return (regex, entry.replace)
        }
    }

    var isEmpty: Bool { patterns.isEmpty }

    func apply(_ text: String) -> String {
        var result = text
        for (regex, replacement) in patterns {
            let matches = regex.matches(in: result, range: NSRange(result.startIndex..., in: result))
            for match in matches.reversed() {
                guard let range = Range(match.range, in: result) else { continue }
                var value = replacement
                if result[range].first?.isUppercase == true, let firstLetter = value.first {
                    value = firstLetter.uppercased() + value.dropFirst()
                }
                result.replaceSubrange(range, with: value)
            }
        }
        return result
    }

    // MARK: Uložení

    static func load(from defaults: UserDefaults = .standard) -> Glossary {
        Glossary(entries: loadEntries(from: defaults))
    }

    static func loadEntries(from defaults: UserDefaults = .standard) -> [GlossaryEntry] {
        guard let data = defaults.data(forKey: key),
              let entries = try? JSONDecoder().decode([GlossaryEntry].self, from: data) else { return [] }
        return entries
    }

    static func save(_ entries: [GlossaryEntry], to defaults: UserDefaults = .standard) {
        let kept = entries.filter { !$0.find.trimmingCharacters(in: .whitespaces).isEmpty }
        if let data = try? JSONEncoder().encode(kept) { defaults.set(data, forKey: key) }
    }
}
