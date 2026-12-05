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

    /// Poznámky o mluvčím, osloveném a oslovení; jen jisté údaje, nejistý odhad by model poslechl.
    static func notes(hint: GenderHint, formality: Int, group: Bool) -> [String] {
        var notes: [String] = []
        if hint.speakerCertain, let speaker = hint.speaker {
            notes.append("The speaker is \(speaker == .female ? "a woman" : "a man").")
        }
        if group {
            notes.append("The speaker is talking to several people (plural \"you\").")
        } else {
            if hint.addresseeCertain, let addressee = hint.addressee {
                notes.append("The person spoken to is \(addressee == .female ? "a woman" : "a man").")
            }
            if formality > 0 {
                notes.append("Address the listener formally (vykání).")
            } else if formality < 0 {
                notes.append("Address the listener informally (tykání).")
            }
        }
        return notes
    }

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

    /// Odpověď modelu → jedna replika (bez uvozovek, vysvětlivek a zopakovaného kontextu).
    static func clean(_ output: String, source: String) -> String {
        var text = output.trimmingCharacters(in: .whitespacesAndNewlines)
        // Zbytky šablony nebo myšlení.
        if let end = text.range(of: "</think>") { text = String(text[end.upperBound...]) }
        let lines = text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        // Model občas přidá druhý odstavec (vysvětlení nebo přeložený kontext): ponechá se tolik řádků
        // jako v originálu.
        let sourceLines = max(1, source.split(separator: "\n").count)
        text = lines.prefix(sourceLines).joined(separator: " ")
        for (open, close) in [("\"", "\""), ("„", "“"), ("“", "”"), ("«", "»")]
            where text.hasPrefix(open) && text.hasSuffix(close) && text.count > 2 && !source.hasPrefix(open) {
            text = String(text.dropFirst().dropLast())
        }
        return text.trimmingCharacters(in: .whitespaces)
    }
}
