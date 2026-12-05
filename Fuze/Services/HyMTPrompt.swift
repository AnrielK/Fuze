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

    /// Úkoly pro model ve tvaru šablony „Personalization“ z karty modelu (na ni je model trénovaný,
    /// volné poznámky přehlíží). Jen jisté údaje; nejistý odhad by model poslechl.
    static func notes(hint: GenderHint, formality: Int, group: Bool) -> [String] {
        var notes: [String] = []
        if hint.speakerCertain, let speaker = hint.speaker {
            notes.append(speaker == .female
                ? "The speaker is a woman: use feminine forms when she talks about herself (byla jsem, ráda, sama)."
                : "The speaker is a man: use masculine forms when he talks about himself (byl jsem, rád, sám).")
        }
        if group {
            notes.append("\"You\" means several people: use the Czech plural (vy, vás, vám, jste, pojďte), never ty/tě/jsi.")
        } else {
            if hint.addresseeCertain, let addressee = hint.addressee {
                notes.append(addressee == .female
                    ? "The listener is a woman: use feminine forms for \"you\" (byla jsi, měla bys, ráda)."
                    : "The listener is a man: use masculine forms for \"you\" (byl jsi, měl bys, rád).")
            }
            if formality > 0 {
                notes.append("Address the listener formally with vykání (vy, vás, jste, můžete), never ty/tě/jsi.")
            } else if formality < 0 {
                notes.append("Address the listener informally with tykání (ty, tě, jsi, můžeš), never vykání.")
            }
        }
        return notes
    }

    static func user(text: String, target: String, previous: [String], notes: [String]) -> String {
        let language = languageName(target)
        // Bez kontextu a úkolů výchozí šablona z karty modelu.
        guard !previous.isEmpty || !notes.isEmpty else {
            return "Translate the following text into \(language).\n"
                + "Note that you should only output the translated result without any additional explanation:\n\n\(text)"
        }
        var parts: [String] = []
        if !previous.isEmpty {
            // Kontext mimo šablonu úkolů: v [Background Information] ho model překládal s replikou.
            parts.append("Previous subtitle lines (context only, do not translate them):\n"
                         + previous.map { "- \($0)" }.joined(separator: "\n"))
        }
        parts.append("[Source Text]\n\(text)")
        var tasks = notes
        tasks.append("Translate only the [Source Text] into \(language). Output just its translation, "
                     + "nothing from the previous lines and no explanation.")
        parts.append("[Translation Tasks]\n" + tasks.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n"))
        return parts.joined(separator: "\n\n")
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
