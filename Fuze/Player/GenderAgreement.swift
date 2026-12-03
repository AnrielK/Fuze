import Foundation

/// Oprava rodu v hotovém českém překladu, když je rod mluvčího nebo oslovovaného jistý (hlas, popisek,
/// oslovení). Model nápovědu rodu poslechne jen někdy („Šel jsem, jedl a plaval“ i když mluví žena).
///
/// Věta se rozdělí na úseky (interpunkce a spojky „že“, „když“, „aby“…). V úseku s „jsem“, „bych“,
/// „abych“ mluví mluvčí o sobě: příčestí („šel“, „jedl“, „plaval“) a přídavná jména hned u „jsem“
/// („jsem unavený“) dostanou rod mluvčího. V úseku s „jsi“, „bys“, „abys“ stejně pro oslovovaného.
enum GenderAgreement {
    static func apply(_ text: String, speaker: Gender?, addressee: Gender?, protected: Set<String> = []) -> String {
        guard speaker != nil || addressee != nil else { return text }
        var words = tokenize(text)
        var clauseStart = 0
        for index in words.indices {
            let token = words[index]
            let endsClause = token.isWord ? false : token.text.contains(where: { ".!?;:…\"„“()".contains($0) })
            let lower = token.text.lowercased()
            let startsClause = token.isWord && clauseStarters.contains(lower) && index > clauseStart
            if startsClause {
                fix(&words, clauseStart..<index, speaker: speaker, addressee: addressee, protected: protected)
                clauseStart = index
            }
            if endsClause || index == words.count - 1 {
                fix(&words, clauseStart..<(index + 1), speaker: speaker, addressee: addressee, protected: protected)
                clauseStart = index + 1
            }
        }
        return words.map(\.text).joined()
    }

    // MARK: Úseky

    private struct Token {
        var text: String
        let isWord: Bool
    }

    private static func tokenize(_ text: String) -> [Token] {
        var tokens: [Token] = []
        var current = ""
        var currentIsWord = false
        for character in text {
            let isWord = character.isLetter
            if !current.isEmpty, isWord != currentIsWord {
                tokens.append(Token(text: current, isWord: currentIsWord))
                current = ""
            }
            current.append(character)
            currentIsWord = isWord
        }
        if !current.isEmpty { tokens.append(Token(text: current, isWord: currentIsWord)) }
        return tokens
    }

    /// Spojky, kterými začíná vedlejší věta s vlastním podmětem.
    private static let clauseStarters: Set<String> = [
        "že", "když", "protože", "jestli", "jestliže", "zda", "aby", "abych", "abys", "abychom", "kdyby", "kdybych",
        "kdybys", "který", "která", "které", "kterého", "kterou", "jak", "co", "kdo", "kde", "kam", "proč", "až",
        "než", "dokud", "zatímco", "pokud", "ať", "ale", "nebo", "zato", "jenže",
    ]
    private static let firstPerson: Set<String> = ["jsem", "bych", "abych", "kdybych"]
    private static let secondPerson: Set<String> = ["jsi", "bys", "abys", "kdybys", "ses", "sis"]

    private static func fix(_ words: inout [Token], _ range: Range<Int>, speaker: Gender?, addressee: Gender?,
                            protected: Set<String>) {
        guard !range.isEmpty else { return }
        let lowers = range.map { words[$0].text.lowercased() }
        let first = lowers.contains(where: firstPerson.contains)
        let second = lowers.contains(where: secondPerson.contains)
        if first, second {
            // „Než jsi přišel do Sparty, byl jsem duch.“: obě osoby, rozdělí se po čárkách.
            let commas = range.filter { !words[$0].isWord && words[$0].text.contains(",") }
            guard !commas.isEmpty else { return }
            var start = range.lowerBound
            for comma in commas + [range.upperBound] {
                if comma > start {
                    fix(&words, start..<comma, speaker: speaker, addressee: addressee, protected: protected)
                }
                start = comma + 1
            }
            return
        }
        guard first != second, let target = first ? speaker : addressee else { return }
        let auxiliaries = first ? firstPerson : secondPerson
        let wordIndices = range.filter { words[$0].isWord }
        for (position, index) in wordIndices.enumerated() {
            let original = words[index].text
            let lower = original.lowercased()
            if protected.contains(lower) { continue }
            // Jména a jiná velká slova uprostřed věty se nemění.
            if original.first?.isUppercase == true, position > 0, index != wordIndices.first { continue }
            var replacement = participle(lower, to: target) ?? shortAdjective(lower, to: target)
            if replacement == nil, position > 0, auxiliaries.contains(words[wordIndices[position - 1]].text.lowercased()) {
                // Přídavné jméno hned za „jsem“/„jsi“: „jsem unavený“ → „jsem unavená“.
                replacement = adjective(lower, to: target)
            }
            if let replacement, replacement != lower { words[index].text = matchCase(replacement, like: original) }
        }
    }

    // MARK: Tvary

    /// Slova na -l a -la, která nejsou příčestí.
    private static let notParticiples: Set<String> = [
        "dál", "cíl", "stůl", "anděl", "hotel", "model", "díl", "sál", "styl", "kostel", "král", "generál", "admirál",
        "manžel", "kanál", "signál", "ideál", "festival", "materiál", "orel", "popel", "kotel", "pytel", "úhel", "uhel",
        "sval", "vůl", "pól", "bůh", "mol", "šál", "fotbal", "ples", "apel", "hel", "nul", "pul", "el", "il", "al",
        "síla", "škola", "hala", "vila", "pila", "mula", "cela", "kola", "aula", "skála", "chvíla", "bula", "mola",
        "tabula", "gala", "fala", "lala", "cola", "gorila", "parabola", "pravidla", "sila", "zla", "čela", "kla",
    ]

    /// Příčestí minulé: šel ↔ šla, jedl ↔ jedla, plaval ↔ plavala.
    private static func participle(_ word: String, to gender: Gender) -> String? {
        guard word.count >= 3, !notParticiples.contains(word), !word.hasSuffix("tel") else { return nil }
        switch gender {
        case .female:
            guard word.hasSuffix("l") else { return nil }
            if word.hasSuffix("šel") { return String(word.dropLast(3)) + "šla" }
            return word + "a"
        case .male:
            if word.hasSuffix("šla") { return String(word.dropLast(3)) + "šel" }
            guard word.hasSuffix("la"), word.count >= 4 else { return nil }
            return String(word.dropLast())
        }
    }

    /// Krátké tvary: rád ↔ ráda, sám ↔ sama, připraven ↔ připravena.
    private static let shortForms: [(male: String, female: String)] = [
        ("rád", "ráda"), ("sám", "sama"), ("připraven", "připravena"), ("ztracen", "ztracena"), ("nucen", "nucena"),
        ("schopen", "schopna"), ("hotov", "hotova"), ("zvědav", "zvědava"), ("nemocen", "nemocna"), ("vděčen", "vděčna"),
        ("povinen", "povinna"), ("ochoten", "ochotna"), ("spokojen", "spokojena"), ("překvapen", "překvapena"),
        ("zraněn", "zraněna"), ("zamilován", "zamilována"), ("unaven", "unavena"), ("jist", "jista"),
    ]

    private static func shortAdjective(_ word: String, to gender: Gender) -> String? {
        for pair in shortForms {
            if gender == .female, word == pair.male { return pair.female }
            if gender == .male, word == pair.female { return pair.male }
        }
        return nil
    }

    /// Přídavné jméno v 1. pádě: unavený ↔ unavená.
    private static func adjective(_ word: String, to gender: Gender) -> String? {
        guard word.count >= 4 else { return nil }
        switch gender {
        case .female: return word.hasSuffix("ý") ? String(word.dropLast()) + "á" : nil
        case .male: return word.hasSuffix("á") ? String(word.dropLast()) + "ý" : nil
        }
    }

    private static func matchCase(_ word: String, like original: String) -> String {
        guard let first = original.first, first.isUppercase else { return word }
        return word.prefix(1).uppercased() + word.dropFirst()
    }
}
