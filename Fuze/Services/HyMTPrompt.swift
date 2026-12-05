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
            parts.append("[Background Information]\nPrevious subtitle lines of the same scene:\n"
                         + previous.map { "- \($0)" }.joined(separator: "\n"))
        }
        parts.append("[Source Text]\n\(text)")
        var tasks = notes
        tasks.append("Translate the [Source Text] into \(language)"
                     + (previous.isEmpty ? "" : ", taking the background information into consideration")
                     + ". Only output the translated result, without the background and without any explanation.")
        parts.append("[Translation Tasks]\n" + tasks.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n"))
        return parts.joined(separator: "\n\n")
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
