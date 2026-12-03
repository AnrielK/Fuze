import Foundation

/// Skloňování jmen postav v offline překladu.
///
/// Model jména skloňuje sám, ale nezná jejich rod a některá zná jako slova: z „Paris“ udělá Paříž
/// („Šel jsem tam s Paříží“), ženská jména bez -a skloňuje jako mužská („Briseisovi“). Proto se jméno
/// postavy před překladem nahradí zástupným jménem stejného rodu, které model skloňuje spolehlivě
/// (Boris, Anna). Z tvaru zástupného jména v překladu se pozná pád („Borisovi“ = 3. pád) a dosadí se
/// stejný pád skutečného jména podle českých pravidel („Parisovi“). Model navíc podle zástupného jména
/// volí rod slovesa („Anna byla unavená“ → „Briseis byla unavená“).
enum NameDeclension {
    enum Case: Hashable, Sendable {
        case nominative, genitive, dative, accusative, vocative, locative, instrumental
        /// Přivlastňovací přídavné jméno („Parisův“, „Helenin“) s koncovkou za kmenem („ův“, „ova“…).
        case possessive(String)
    }

    // MARK: Tvary skutečného jména

    /// Tvar jména v daném pádě podle koncovky a rodu (cizí jména v českých titulcích).
    static func form(of name: String, gender: Gender, case grammaticalCase: Case) -> String {
        gender == .male ? masculine(name, grammaticalCase) : feminine(name, grammaticalCase)
    }

    private static let vowels = Set("aeiouyáéíóúůýě")
    private static let softAfter = Set("sxzcčjřšžťďň")

    private static func masculine(_ name: String, _ c: Case) -> String {
        let lower = name.lowercased()
        guard let last = lower.last else { return name }
        var possessiveSuffix: String?
        if case .possessive(let suffix) = c { possessiveSuffix = suffix }
        // Řecká jména na -les/-tes/-des: Achilles → Achilla, Achillovi, Achille, Achillem, Achillův.
        if lower.count >= 8, ["les", "tes", "des"].contains(String(lower.suffix(3))) {
            let stem = String(name.dropLast(2))
            if c == .nominative { return name }
            return regular(stem, c, genitive: "a", vocative: "e", possessive: possessiveSuffix)
        }
        // Řecká a latinská -us/-eus: Odysseus → Odyssea, Odysseovi, Odyssee, Odysseem, Odysseův.
        if lower.hasSuffix("us"), lower.count > 4 {
            let stem = String(name.dropLast(2))
            if c == .nominative { return name }
            return regular(stem, c, genitive: "a", vocative: "e", possessive: possessiveSuffix)
        }
        switch last {
        case "o":
            let stem = String(name.dropLast())
            if c == .vocative || c == .nominative { return name }
            return regular(stem, c, genitive: "a", vocative: "o", possessive: possessiveSuffix)
        case "a":
            let stem = String(name.dropLast())
            switch c {
            case .nominative: return name
            case .genitive: return stem + "y"
            case .accusative: return stem + "u"
            case .vocative: return stem + "o"
            case .instrumental: return stem + "ou"
            case .dative, .locative: return stem + "ovi"
            case .possessive(let suffix): return stem + suffix
            }
        case "y", "i":
            // Harry → Harryho, Harrymu, o Harrym, s Harrym; přivlastnění „Harryho dům“.
            switch c {
            case .nominative, .vocative: return name
            case .genitive, .accusative, .possessive: return name + "ho"
            case .dative: return name + "mu"
            case .locative, .instrumental: return name + "m"
            }
        case "e" where lower.count > 3 && !vowels.contains(lower.dropLast().last ?? "a"):
            // Anglické němé -e: Mike → Mika, Mikovi, Miku, Mikem, Mikův.
            let stem = String(name.dropLast())
            let vocative = stem.lowercased().hasSuffix("k") ? "u" : "e"
            if c == .nominative { return name }
            return regular(stem, c, genitive: "a", vocative: vocative, possessive: possessiveSuffix)
        default:
            guard !vowels.contains(last) else { return name }  // jiné samohlásky se neskloňují
            let soft = softAfter.contains(last)
            let vocative: String
            if lower.hasSuffix("ch") || "khg".contains(last) {
                vocative = "u"  // Jack → Jacku
            } else if soft {
                vocative = "i"  // Paris → Parisi
            } else if lower.hasSuffix("el") {
                vocative = "i"  // Michael → Michaeli
            } else {
                vocative = "e"  // Hector → Hectore, Tom → Tome
            }
            if c == .nominative { return name }
            return regular(name, c, genitive: soft ? "e" : "a", vocative: vocative, possessive: possessiveSuffix)
        }
    }

    private static func regular(_ stem: String, _ c: Case, genitive: String, vocative: String, possessive: String?) -> String {
        switch c {
        case .nominative: stem
        case .genitive, .accusative: stem + genitive
        case .dative, .locative: stem + "ovi"
        case .vocative: stem + vocative
        case .instrumental: stem + "em"
        case .possessive: stem + (possessive ?? "ův")
        }
    }

    private static func feminine(_ name: String, _ c: Case) -> String {
        let lower = name.lowercased()
        // Ženská jména bez -a (Helen, Briseis, Kate) se neskloňují; přivlastnění „Helenin“, „Katein“.
        guard lower.hasSuffix("a"), lower.count > 1 else {
            if case .possessive(let suffix) = c { return name + suffix }
            return name
        }
        let stem = String(name.dropLast())
        if lower.hasSuffix("ia") {
            // Julia → Julie, Julii, Julii, Julie, Julií, Juliin.
            switch c {
            case .nominative: return name
            case .genitive, .vocative: return stem + "e"
            case .dative, .accusative, .locative: return stem + "i"
            case .instrumental: return stem + "í"
            case .possessive(let suffix): return stem + suffix
            }
        }
        switch c {
        case .nominative: return name
        case .genitive: return stem + (softAfter.contains(stem.lowercased().last ?? "a") ? "e" : "y")
        case .accusative: return stem + "u"
        case .vocative: return stem + "o"
        case .instrumental: return stem + "ou"
        case .dative, .locative: return softened(stem) + (softAfter.contains(stem.lowercased().last ?? "a") ? "i" : "")
        case .possessive(let suffix): return possessiveStem(stem) + suffix
        }
    }

    /// 3. a 6. pád ženských jmen na -a: Anna → Anně, Sára → Sáře, Erika → Erice, Olga → Olze.
    private static func softened(_ stem: String) -> String {
        let lower = stem.lowercased()
        if lower.hasSuffix("ch") { return String(stem.dropLast(2)) + "še" }
        guard let last = lower.last else { return stem }
        switch last {
        case "n", "d", "t", "m", "b", "p", "v", "f": return stem + "ě"
        case "r": return String(stem.dropLast()) + "ře"
        case "k": return String(stem.dropLast()) + "ce"
        case "h", "g": return String(stem.dropLast()) + "ze"
        case _ where softAfter.contains(last): return stem
        default: return stem + "e"
        }
    }

    /// Kmen přivlastnění: Sára → Sářin, Erika → Eričin, Olga → Olžin.
    private static func possessiveStem(_ stem: String) -> String {
        let lower = stem.lowercased()
        if lower.hasSuffix("ch") { return String(stem.dropLast(2)) + "š" }
        switch lower.last {
        case "r": return String(stem.dropLast()) + "ř"
        case "k": return String(stem.dropLast()) + "č"
        case "h", "g": return String(stem.dropLast()) + "ž"
        default: return stem
        }
    }

    // MARK: Zástupná jména

    private struct Placeholder {
        let name: String
        let gender: Gender
        /// Tvary v překladu a pád, který znamenají (včetně variant, které model občas použije:
        /// „Řekni Igoru“, „Dal jsem meč Nine“).
        let forms: [(String, Case)]
        /// Kmen, za kterým následuje koncovka přivlastnění („Boris|ův“, „Ann|in“).
        let possessiveStem: String
        let possessiveSuffixes: [String]
    }

    private static let masculinePossessive = ["ův", "ova", "ovo", "ovy", "ových", "ovým", "ovými", "ovou", "ově", "ovu"]
    private static let femininePossessive = ["in", "ina", "ino", "iny", "iných", "iným", "inými", "inou", "ině", "inu"]

    private static let placeholders: [Placeholder] = [
        Placeholder(name: "Boris", gender: .male, forms: [
            ("Boris", .nominative), ("Borise", .genitive), ("Borisovi", .dative), ("Borisi", .vocative),
            ("Borisem", .instrumental)], possessiveStem: "Boris", possessiveSuffixes: masculinePossessive),
        Placeholder(name: "Igor", gender: .male, forms: [
            ("Igor", .nominative), ("Igora", .genitive), ("Igorovi", .dative), ("Igore", .vocative),
            ("Igorem", .instrumental), ("Igoru", .dative)], possessiveStem: "Igor", possessiveSuffixes: masculinePossessive),
        Placeholder(name: "Oleg", gender: .male, forms: [
            ("Oleg", .nominative), ("Olega", .genitive), ("Olegovi", .dative), ("Olegu", .vocative),
            ("Olegem", .instrumental)], possessiveStem: "Oleg", possessiveSuffixes: masculinePossessive),
        Placeholder(name: "Anna", gender: .female, forms: [
            ("Anna", .nominative), ("Anny", .genitive), ("Anně", .dative), ("Annu", .accusative),
            ("Anno", .vocative), ("Annou", .instrumental)], possessiveStem: "Ann", possessiveSuffixes: femininePossessive),
        Placeholder(name: "Nina", gender: .female, forms: [
            ("Nina", .nominative), ("Niny", .genitive), ("Nině", .dative), ("Ninu", .accusative),
            ("Nino", .vocative), ("Ninou", .instrumental), ("Nine", .dative)], possessiveStem: "Nin", possessiveSuffixes: femininePossessive),
        Placeholder(name: "Dana", gender: .female, forms: [
            ("Dana", .nominative), ("Dany", .genitive), ("Daně", .dative), ("Danu", .accusative),
            ("Dano", .vocative), ("Danou", .instrumental), ("Dane", .dative)], possessiveStem: "Dan", possessiveSuffixes: femininePossessive),
    ]

    /// Jména, která jsou zároveň běžná anglická slova; na začátku věty se nenahrazují („Will you…“).
    private static let commonWords: Set<String> = [
        "will", "grace", "hope", "rose", "mark", "bill", "may", "june", "april", "august", "faith", "joy", "summer",
        "autumn", "dawn", "sky", "art", "drew", "pat", "sue", "max", "frank", "earnest", "honey", "angel", "star",
        "victor", "guy", "jack", "jean", "chase", "hunter", "ray", "lane", "brook", "river", "storm", "sunny",
    ]

    struct Substitution: Sendable {
        let text: String
        fileprivate let replacements: [(placeholder: String, name: String, gender: Gender)]
        var isEmpty: Bool { replacements.isEmpty }
        /// „Paris → Boris“ pro diagnostiku.
        var summary: String { replacements.map { "\($0.name) → \($0.placeholder)" }.joined(separator: ", ") }
    }

    /// Nahradí jména postav v anglické replice zástupnými jmény (každé jméno jiným).
    /// `names`: křestní jména postav malými písmeny a jejich rod.
    static func substitute(_ source: String, names: [String: Gender]) -> Substitution {
        guard !names.isEmpty else { return Substitution(text: source, replacements: []) }
        var text = source
        var replacements: [(placeholder: String, name: String, gender: Gender)] = []
        var used = Set<String>()
        let pattern = #/[A-Z][\p{L}'’-]*[\p{L}]/#
        for match in source.matches(of: pattern) {
            let word = String(match.output)
            let lower = word.lowercased()
            guard let gender = names[lower], !replacements.contains(where: { $0.name == word }) else { continue }
            // Na začátku věty jen jména, která nejsou běžnými slovy.
            let before = source[..<match.range.lowerBound].trimmingCharacters(in: .whitespaces)
            let sentenceStart = before.isEmpty || ".!?…-–—\"“„".contains(before.last!)
            if sentenceStart, commonWords.contains(lower) { continue }
            guard let placeholder = placeholders.first(where: {
                $0.gender == gender && !used.contains($0.name) && !source.localizedCaseInsensitiveContains($0.name)
            }) else { continue }
            used.insert(placeholder.name)
            replacements.append((placeholder: placeholder.name, name: word, gender: gender))
        }
        for (placeholder, name, _) in replacements {
            text = text.replacingOccurrences(of: #"\b\#(NSRegularExpression.escapedPattern(for: name))\b"#,
                                             with: placeholder, options: .regularExpression)
        }
        return Substitution(text: text, replacements: replacements)
    }

    /// Vrátí do překladu skutečná jména ve správném pádě; nil, když v překladu některé zástupné jméno
    /// chybí (model ho vynechal nebo změnil) a je lepší přeložit repliku bez nahrazení.
    static func restore(_ translation: String, _ substitution: Substitution) -> String? {
        var text = translation
        for (placeholderName, name, gender) in substitution.replacements {
            guard let placeholder = placeholders.first(where: { $0.name == placeholderName }) else { return nil }
            var found = false
            // Přivlastňovací tvary napřed (delší), pak pády od nejdelšího tvaru.
            for suffix in placeholder.possessiveSuffixes.sorted(by: { $0.count > $1.count }) {
                let form = placeholder.possessiveStem + suffix
                let replaced = replaceWord(form, in: text, with: Self.form(of: name, gender: gender, case: .possessive(suffix)))
                if replaced != text { found = true; text = replaced }
            }
            for (form, grammaticalCase) in placeholder.forms.sorted(by: { $0.0.count > $1.0.count }) {
                let replaced = replaceWord(form, in: text, with: Self.form(of: name, gender: gender, case: grammaticalCase))
                if replaced != text { found = true; text = replaced }
            }
            if !found { return nil }
        }
        return text
    }

    private static func replaceWord(_ word: String, in text: String, with replacement: String) -> String {
        text.replacingOccurrences(of: #"(?<![\p{L}])\#(word)(?![\p{L}])"#, with: replacement, options: .regularExpression)
    }
}
