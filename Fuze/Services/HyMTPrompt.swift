import Foundation

/// Zadání pro překladový model Hy-MT3 (Tencent, 1,8B, MLX). Podle karty modelu: celé jméno jazyka,
/// bez systémové zprávy, kontext (předchozí repliky a poznámky o rodu) před pokynem.
enum HyMTPrompt {
    static func languageName(_ code: String) -> String {
        switch code {
        case "sk": "Slovak"
        case "en": "English"
        case "de": "German"
        case "pl": "Polish"
        default: "Czech"
        }
    }

    /// Poznámky o mluvčím, osloveném a oslovení (jen když jsou pokyny zapnuté). Bez českých příkladů:
    /// malý model je jinak vkládal do překladu („Tecton.“ → „Tecton byl muž. Rád sám.“).
    static func notes(hint: GenderHint, formality: Int, group: Bool) -> [String] {
        var notes: [String] = []
        if hint.speakerCertain, let speaker = hint.speaker {
            notes.append("The speaker is \(speaker == .female ? "a woman" : "a man").")
        }
        if group {
            notes.append("The speaker is talking to several people.")
        } else {
            if hint.addresseeCertain, let addressee = hint.addressee {
                notes.append("The person spoken to is \(addressee == .female ? "a woman" : "a man").")
            }
            if formality > 0 {
                notes.append("Address the listener formally.")
            } else if formality < 0 {
                notes.append("Address the listener informally.")
            }
        }
        return notes
    }

    /// Zadání jako v první verzi (překládala nejlíp): výchozí pokyn z karty modelu, případně předchozí
    /// repliky a poznámky před ním.
    static func user(text: String, target: String, previous: [String], notes: [String]) -> String {
        let language = languageName(target)
        var context: [String] = []
        if !previous.isEmpty {
            context.append("Previous subtitle lines (context only, do not translate them):")
            context += previous.map { "- \($0)" }
        }
        if !notes.isEmpty {
            context.append("Notes: " + notes.joined(separator: " "))
        }
        guard !context.isEmpty else {
            return "Translate the following segment into \(language), without additional explanation.\n\n\(text)"
        }
        return context.joined(separator: "\n")
            + "\nRefer to the information above and translate the following segment into \(language), "
            + "without additional explanation. Translate only this segment.\n\n\(text)"
    }

    /// Odpověď modelu → jedna replika. Model občas přeloží i předchozí repliky z kontextu
    /// (jako řádek navíc nebo na začátku): ty se podle jejich překladů vyhodí.
    static func clean(_ output: String, source: String, previousTranslations: [String] = [],
                      previousSources: [String] = []) -> String {
        var text = output.trimmingCharacters(in: .whitespacesAndNewlines)
        // Zbytky šablony nebo myšlení.
        if let end = text.range(of: "</think>") { text = String(text[end.upperBound...]) }
        for marker in ["[Translation]", "[Source Text]", "Translation:", "Překlad:"] {
            text = text.replacingOccurrences(of: marker, with: "")
        }
        // Předchozí repliky v překladu i v originále (model je někdy jen zopakuje).
        let known = (previousTranslations + previousSources).map(normalized).filter { $0.count >= 4 }
        func repeatsPrevious(_ line: String) -> Bool {
            let value = normalized(line)
            return !value.isEmpty && known.contains { $0 == value || (value.count >= 10 && $0.contains(value)) }
        }
        var lines = text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .map { $0.hasPrefix("- ") ? String($0.dropFirst(2)) : $0 }
            .filter { !$0.isEmpty && !repeatsPrevious($0) }
        // Řádek začínající překladem předchozí repliky („Ano. Byla jsem tam.“): začátek pryč.
        lines = lines.map { line in
            for previous in previousTranslations where previous.count >= 4 && line.count > previous.count + 3
                && normalized(String(line.prefix(previous.count))) == normalized(previous) {
                return String(line.dropFirst(previous.count)).trimmingCharacters(in: .whitespaces)
            }
            return line
        }
        // Řádků víc než v originálu: překlad repliky bývá poslední (kontext jde v zadání před ní),
        // bez kontextu první (za ním případné vysvětlení).
        let sourceLines = max(1, source.split(separator: "\n").count)
        let picked = previousTranslations.isEmpty && previousSources.isEmpty
            ? lines.prefix(sourceLines) : lines.suffix(sourceLines)
        text = picked.joined(separator: " ")
        for (open, close) in [("\"", "\""), ("„", "“"), ("“", "”"), ("«", "»")]
            where text.hasPrefix(open) && text.hasSuffix(close) && text.count > 2 && !source.hasPrefix(open) {
            text = String(text.dropFirst().dropLast())
        }
        return text.trimmingCharacters(in: .whitespaces)
    }

    private static func normalized(_ text: String) -> String {
        String(text.lowercased().filter { $0.isLetter || $0 == " " }).trimmingCharacters(in: .whitespaces)
    }
}
