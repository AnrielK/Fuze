import Foundation

/// Co jazykový model zjistil o replice: oslovení a rod mluvčího a osloveného.
/// Slouží offline modelu jako značky (`<inf>`/`<frm>`, `<spk_m>`…), překládá se pak bez internetu.
struct AddressNote: Codable, Hashable, Sendable {
    var address: Addressing?
    var speaker: Gender?
    var addressee: Gender?

    var isEmpty: Bool { address == nil && speaker == nil && addressee == nil }

    /// Poznámka pro skupinu titulků (věta přes víc titulků): první známý údaj z každé repliky.
    static func merged(_ notes: [AddressNote?]) -> AddressNote? {
        var result = AddressNote()
        for note in notes.compactMap({ $0 }) {
            result.address = result.address ?? note.address
            result.speaker = result.speaker ?? note.speaker
            result.addressee = result.addressee ?? note.addressee
        }
        return result.isEmpty ? nil : result
    }
}

extension GenderHint {
    /// Nápověda doplněná o rozpis od jazykového modelu. Model zná postavy, vztahy a jména mluvčích,
    /// takže jeho rod mluvčího má přednost i před hlasem: rozpoznání hlasu chybuje u dětí (chlapec
    /// zní jako žena) a u šepotu. Hlas zůstává tam, kde model rod mluvčího neuvede.
    func merged(with note: AddressNote?) -> GenderHint {
        guard let note else { return self }
        var hint = self
        if let speaker = note.speaker {
            hint.speaker = speaker
            hint.speakerCertain = true
        }
        if let addressee = note.addressee {
            hint.addressee = addressee
            hint.addresseeCertain = true
        }
        hint.address = note.address
        return hint
    }
}

/// Zadání pro jazykový model: ke každé anglické replice tříznakový kód oslovení a rodu.
enum AddressPrompt {
    static let system = """
    You annotate English film subtitles for a translator into Czech, who must know for every line how the \
    speaker addresses the listener and the genders of both. The input is JSON: "film" names the film or \
    episode, "characters" lists the cast with gender, "previous" are the lines just before with their codes \
    (context only), "lines" are the lines to annotate.
    For each line give a code of three characters followed by a space and "Speaker>Listener" names (or "?"):
    1. Address: T = informal singular (Czech "ty"), V = formal singular (Czech "vy" to one person), \
    P = speaking to several people or a group, - = the line does not address anyone (no "you", no \
    imperative, no vocative).
    2. Speaker gender: M, F or - if unknown.
    3. Listener gender: M, F or - if unknown or several people.
    Use what you know about the film, its characters and their relationships. Family, friends, lovers, \
    children, soldiers among themselves and superiors to subordinates (a king to his warriors, a master to \
    a servant, an adult to a child) use T; strangers, subordinates to superiors (a subject to a king, \
    a boy to a famous hero, a servant to a master) use V. Keep the same choice for the same pair of \
    characters through the whole film. Dialogue lines starting with "-" have two speakers: code the first.
    Reply with JSON only: {"lines": ["TMM Agamemnon>Achilles", "VMM Boy>Achilles", "--- ?", ...]} with \
    exactly one entry per input line, in order.
    """

    static func user(lines: [String], previous: [(line: String, code: String)], work: String,
                     characters: [(name: String, gender: Gender)]) -> String {
        var payload: [String: Any] = ["lines": lines]
        if !work.isEmpty { payload["film"] = work }
        if !previous.isEmpty { payload["previous"] = previous.map { ["line": $0.line, "code": $0.code] } }
        if !characters.isEmpty {
            payload["characters"] = characters.prefix(40).map {
                ["name": $0.name, "gender": $0.gender == .female ? "female" : "male"]
            }
        }
        let data = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])) ?? Data()
        return "Annotate the subtitle lines in this JSON and reply in JSON:\n" + String(decoding: data, as: UTF8.self)
    }

    /// Kód jedné repliky („TMM Agamemnon>Achilles“, „V,M,M“, „---“) → poznámka.
    static func note(_ code: String) -> AddressNote {
        let upper = code.uppercased().replacingOccurrences(of: "?", with: "-")
        let allowed = "TVPMF-"
        // Kód je první slovo („TMM Agamemnon>Achilles“), nebo znaky oddělené čárkami („T, M, M“).
        let first = upper.split(separator: " ").first.map { $0.filter { allowed.contains($0) } } ?? ""
        let chars = first.count == 3 ? Array(first) : Array(upper.prefix(9).filter { allowed.contains($0) }.prefix(3))
        guard chars.count == 3 else { return AddressNote() }
        func gender(_ c: Character) -> Gender? { c == "M" ? .male : c == "F" ? .female : nil }
        return AddressNote(address: Addressing(rawValue: String(chars[0])), speaker: gender(chars[1]),
                           addressee: chars[0] == "P" ? nil : gender(chars[2]))
    }

    /// Kódy z odpovědi; nil, když odpověď není JSON se stejným počtem řádků.
    static func parse(_ reply: String, count: Int) -> [String]? {
        var text = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("```") {
            text = text.split(separator: "\n", omittingEmptySubsequences: false).dropFirst().joined(separator: "\n")
            if let fence = text.range(of: "```", options: .backwards) { text = String(text[..<fence.lowerBound]) }
        }
        guard let start = text.firstIndex(where: { $0 == "{" || $0 == "[" }) else { return nil }
        let data = Data(text[start...].utf8)
        let object = try? JSONSerialization.jsonObject(with: data)
        let list = (object as? [String: Any])?["lines"] as? [Any] ?? object as? [Any]
        guard let list, list.count == count else { return nil }
        return list.map { item in
            if let string = item as? String { return string }
            if let dict = item as? [String: Any] { return (dict["code"] as? String) ?? (dict.values.first as? String) ?? "" }
            return ""
        }
    }
}
