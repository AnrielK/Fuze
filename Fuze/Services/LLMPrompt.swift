import Foundation

/// Zadání a čtení odpovědi pro překlad titulků jazykovým modelem (Gemini, ChatGPT).
/// Posílá se dávka replik najednou: model vidí celou scénu, takže pozná, kdo s kým mluví
/// (rod, tykání/vykání), a z předchozích už přeložených replik drží návaznost.
enum LLMPrompt {
    static func languageName(_ code: String) -> String {
        let names = ["cs": "Czech", "sk": "Slovak", "pl": "Polish", "de": "German", "en": "English", "fr": "French",
                     "es": "Spanish", "it": "Italian", "hu": "Hungarian", "uk": "Ukrainian", "ru": "Russian",
                     "pt": "Portuguese", "nl": "Dutch", "hr": "Croatian", "sl": "Slovenian", "sr": "Serbian"]
        return names[code.lowercased()] ?? Locale(identifier: "en").localizedString(forLanguageCode: code) ?? code
    }

    static func system(target: String) -> String {
        let language = languageName(target)
        return """
        You translate film and TV subtitles into \(language). The input is JSON:
        "lines" are consecutive subtitle lines to translate (a line may contain a line break, or two speakers \
        each starting with "-"); "previous" are earlier lines with their existing translations, only for \
        continuity, do not translate them again; "characters" lists the cast with their gender; "film" names \
        the film or episode: use what you know about its characters and their relationships.
        Rules:
        - Translate every line. Keep the order and the number of lines; never merge, split or skip lines. \
        Keep line breaks and leading dashes where they are.
        - Write natural spoken \(language) as in professional subtitles, concise and idiomatic, not word for word.
        - Work out from the dialogue who is speaking and to whom. Use the correct grammatical gender of the \
        speaker and of the person addressed (past tense, adjectives), and singular or plural "you".
        - Choose informal or formal address by the relationship (family, friends, lovers and soldiers among \
        themselves informal; strangers, servants to masters, subjects to kings formal) and keep it consistent.
        - Use the usual \(language) form of names and decline them correctly.
        - Translate sound descriptions in brackets; keep music symbols and formatting marks.
        Reply with JSON only: {"lines": [...]} with exactly one translated string per input line.
        """
    }

    /// Obsah zprávy: JSON s replikami, předchozími překlady a postavami.
    static func user(lines: [String], previous: [(source: String, translation: String)],
                     characters: [(name: String, gender: Gender)], work: String = "") -> String {
        var payload: [String: Any] = ["lines": lines]
        if !work.isEmpty { payload["film"] = work }
        if !previous.isEmpty {
            payload["previous"] = previous.map { ["source": $0.source, "translation": $0.translation] }
        }
        if !characters.isEmpty {
            payload["characters"] = characters.prefix(40).map {
                ["name": $0.name, "gender": $0.gender == .female ? "female" : "male"]
            }
        }
        let data = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])) ?? Data()
        // OpenAI s formátem json_object vyžaduje slovo „JSON“ přímo ve zprávě.
        return "Translate the subtitle lines in this JSON and reply in JSON:\n" + String(decoding: data, as: UTF8.self)
    }

    /// Překlady z odpovědi; nil, když odpověď není JSON se stejným počtem řádků.
    static func parse(_ reply: String, count: Int) -> [String]? {
        var text = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        // Některé modely obalí JSON do bloku ```json … ```.
        if text.hasPrefix("```") {
            text = text.split(separator: "\n", omittingEmptySubsequences: false).dropFirst()
                .joined(separator: "\n")
            if let fence = text.range(of: "```", options: .backwards) { text = String(text[..<fence.lowerBound]) }
        }
        if let start = text.firstIndex(where: { $0 == "{" || $0 == "[" }) { text = String(text[start...]) }
        guard let data = text.data(using: .utf8), let json = try? JSONSerialization.jsonObject(with: data) else {
            return nil
        }
        let lines = (json as? [String: Any])?["lines"] ?? json
        guard let array = lines as? [Any] else { return nil }
        let strings = array.compactMap { item -> String? in
            if let string = item as? String { return string }
            // {"id": 1, "text": "…"} místo prostého textu.
            return (item as? [String: Any]).flatMap { ($0["text"] ?? $0["translation"]) as? String }
        }
        guard strings.count == count, strings.count == array.count else { return nil }
        return strings
    }
}
