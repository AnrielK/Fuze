import Foundation

/// Rod mluvčího a oslovovaného jako nápověda pro offline překlad.
/// Model se dá řídit větou vnucenou jako kontext („I am a woman.“ → „Jsem žena.“): pak píše
/// „Přišla jsem sama“ místo „Přišel jsem sám“. Odkud se rod bere:
/// 1. oslovení v replice („Helen, …“, „…, sir.“, „my lady“) a rod postav z TMDB,
/// 2. kdo odpovídá: na oslovení obvykle reaguje oslovený (jen při rychlé odpovědi),
/// 3. popisky mluvčího v titulcích pro neslyšící („HELEN:“, „WOMAN:“),
/// 4. hlas v úseku titulku (VoiceAnalyzer), je-li zapnutý.
enum Gender: String, Sendable, Hashable, Codable {
    case female, male
}

/// Jak replika oslovuje: tykání, vykání jedné osobě, nebo množné číslo (skupina).
enum Addressing: String, Sendable, Hashable, Codable {
    case informal = "T", formal = "V", plural = "P"
}

/// Projeví se rod mluvčího / osloveného v češtině? Jen když anglická věta obsahuje minulý čas,
/// podmiňovací způsob nebo přídavné jméno u „I'm“/„you're“. Model dotrénovaný na značky by jinak rod
/// ukázal násilím („Do you want…“ → „Chtěla bys…“ místo „Chceš…“).
enum GenderCue {
    private static let irregular = "went|came|saw|made|took|said|told|knew|thought|found|gave|got|left|felt|heard|met|"
        + "ran|ate|swam|wrote|lost|kept|brought|bought|became|began|fell|forgot|spoke|stood|understood|won|sat|slept|"
        + "woke|did|was|were|had|been|done|seen|known|given|gone|taken|eaten|written|forgotten|spoken|become|"
        + "broke|broken|chose|chosen|drove|driven|flew|flown|grew|hid|hidden|meant|paid|sent|sold|spent|threw|wore"
    private static let modal = "would|could|should|might|must have|used to|wanted|needed|tried|promised"
    // Po „I'm“ / „you're“ přídavné jméno, ne -ing ani člen, předložka či zájmeno.
    private static let notAdjective = "a|an|the|not|so|just|here|there|in|at|on|from|with|to|your|his|her|my|our|"
        + "their|this|that|what|who|sorry|going|gonna|back|out|home|still|always|never|also|only|all|very|really|ok|okay"

    private static func matches(_ text: String, subject: String, inverted: String) -> Bool {
        let low = text.lowercased().replacingOccurrences(of: "’", with: "'")
        let patterns = [
            #"\b\#(subject) (\#(modal)|\#(irregular)|\w*[^e\W]ed)(n't)?\b"#,
            #"\b\#(subject) (did|would|could|should|was|were|had)n't\b"#,
            #"\b\#(subject)'d\b"#,
            #"\b\#(subject)('ve| have) (\#(irregular)|\w*[^e\W]ed)\b"#,
            #"\b\#(subject)('ve| have) (never|just|already|always|not|n't) "#,
            #"\b(would|could|should|did|were|was|had|have)(n't)? \#(inverted)\b"#,
        ]
        if patterns.contains(where: { low.range(of: $0, options: .regularExpression) != nil }) { return true }
        // „I'm ready“, „you're tired“: přídavné jméno nese rod.
        let be = subject == "i" ? #"i'm|i am"# : #"you're|you are|you were|are you|were you"#
        let adjective = #"\b(\#(be)) (?:(?:not|so|very|really|too|just|still|quite|always|never) )*(?!(\#(notAdjective))\b)([a-z]+)\b"#
        guard let range = low.range(of: adjective, options: .regularExpression) else { return false }
        let word = low[range].split(separator: " ").last.map(String.init) ?? ""
        return !word.hasSuffix("ing")
    }

    static func speaker(_ text: String) -> Bool { matches(text, subject: "i", inverted: "i") }
    static func addressee(_ text: String) -> Bool { matches(text, subject: "you", inverted: "you") }
}

struct GenderHint: Hashable, Sendable {
    var speaker: Gender?
    var addressee: Gender?
    /// Rod je jistý (popisek, hlas, oslovení), ne jen odhad z návaznosti replik; jen jistý rod
    /// smí přepsat tvary v hotovém překladu (GenderAgreement).
    var speakerCertain = false
    var addresseeCertain = false
    /// Oslovení z rozpisu od jazykového modelu (AddressPlanner); nil = podle scény.
    var address: Addressing?

    var isEmpty: Bool { speaker == nil && addressee == nil }

    /// Anglická věta-nápověda, kterou model dostane před replikou. Jen jedna: dvojitá nápověda
    /// („I am a man. You are a woman.“) model mate. Podle věty: mluví-li o sobě („I“, „me“),
    /// rod mluvčího, jinak oslovuje-li („you“), rod oslovovaného.
    func prime(for source: String) -> String {
        let words = Set(source.lowercased().replacingOccurrences(of: "’", with: "'")
            .split { !$0.isLetter && $0 != "'" }.map(String.init))
        if let speaker, !words.isDisjoint(with: Self.firstPerson) {
            return speaker == .female ? "I am a woman." : "I am a man."
        }
        if let addressee, !words.isDisjoint(with: Self.secondPerson) {
            return addressee == .female ? "You are a woman." : "You are a man."
        }
        return ""
    }

    private static let firstPerson: Set<String> = ["i", "i'm", "i've", "i'll", "i'd", "me", "myself", "im"]
    private static let secondPerson: Set<String> = ["you", "you're", "you've", "you'll", "you'd", "yourself",
                                                    "youre", "ya"]
}

/// Jména postav a jejich rod (z TMDB). Klíčem jsou jednotlivá slova jména malými písmeny;
/// slovo, které mají postavy obojího rodu, se vynechá.
struct CastGenders: Sendable {
    private(set) var names: [String: Gender] = [:]
    /// Jen první slova jmen („Helen of Troy“ → helen): ta se skloňují (NameDeclension),
    /// ostatní slova bývají místa nebo příjmení („Troy“).
    private(set) var givenNames: [String: Gender] = [:]
    /// Postavy, jak je vrátilo TMDB (pro překlad jazykovým modelem).
    private(set) var characters: [(name: String, gender: Gender)] = []

    init(characters: [(name: String, gender: Gender)] = []) {
        self.characters = characters
        var found: [String: Gender] = [:]
        var given: [String: Gender] = [:]
        var ambiguous = Set<String>()
        for (name, gender) in characters {
            let tokens = Self.tokens(of: name)
            for token in tokens {
                if let existing = found[token], existing != gender { ambiguous.insert(token) }
                found[token] = gender
            }
            if let first = tokens.first { given[first] = gender }
        }
        names = found.filter { !ambiguous.contains($0.key) }
        givenNames = given.filter { !ambiguous.contains($0.key) }
    }

    var isEmpty: Bool { names.isEmpty }

    /// Slova jména postavy, podle kterých se pozná v replice: „Helen of Troy“ → helen, troy;
    /// „Jack 'Bud' Smith (voice)“ → jack, bud, smith. Tituly a obecná slova se vynechají.
    static func tokens(of character: String) -> [String] {
        let cleaned = character.replacingOccurrences(of: #"\([^)]*\)"#, with: " ", options: .regularExpression)
        return cleaned.split { !$0.isLetter && $0 != "-" && $0 != "'" && $0 != "’" }
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "'’-")) }
            .filter { word in
                guard let first = word.first, first.isUppercase, word.count >= 3 else { return false }
                return !ignored.contains(word.lowercased())
            }
            .map { $0.lowercased() }
    }

    private static let ignored: Set<String> = [
        "the", "and", "von", "van", "der", "del", "mrs", "miss", "lord", "lady", "king", "queen", "prince",
        "princess", "sir", "agent", "officer", "doctor", "captain", "general", "father", "mother", "young",
        "old", "little", "big", "voice", "uncredited", "himself", "herself", "narrator", "man", "woman",
        "girl", "boy", "guard", "soldier", "detective", "sergeant", "uncle", "aunt", "brother", "sister",
    ]

    func gender(of word: String) -> Gender? { names[word.lowercased()] }
}

/// Sleduje repliky jedné scény a odhaduje rod mluvčího a oslovovaného.
struct SpeakerTracker {
    var cast: CastGenders

    /// Poslední replika, na kterou se navazuje. Přehrávač ji nastavuje sám (živý překlad a předpřeklad
    /// se střídají), jinak ji drží `hint`.
    struct Previous: Sendable {
        let end: Double
        let speaker: Gender?
        let addressee: Gender?
        let addresseeName: String?
        let speakerCertain: Bool
        let addresseeCertain: Bool
        /// Otisk hlasu (VoiceAnalyzer), podle kterého se pozná, jestli mluví stejný člověk.
        var voicePrint: [Float]? = nil
        /// Začátek textu repliky (diagnostika: na kterou repliku se navazovalo).
        var text: String? = nil
    }
    var previous: Previous?

    /// Stejný člověk podle otisků hlasu; nil, když se to z otisků poznat nedá.
    enum Person: Sendable { case same, different }
    /// Ve filmu (hudba, vítr, stejný mikrofon) mají i dva různí muži podobnost klidně 0,6. Pod 0,4 je
    /// to jistě jiný člověk, nad 0,7 stejný, mezi tím rozhodne srovnání s dřívějšími replikami scény.
    static let differentBelow: Float = 0.4
    static let sameAbove: Float = 0.7

    /// Otisky dřívějších replik scény (bez té předchozí); přehrávač je nastavuje ze sdílené paměti.
    var earlierPrints: [[Float]] = []

    static func similarity(_ a: [Float]?, _ b: [Float]?) -> Float? {
        guard let a, let b, a.count == b.count, !a.isEmpty else { return nil }
        return zip(a, b).reduce(0) { $0 + $1.0 * $1.1 }
    }

    /// Jak jinak se `a` a `b` podobají dřívějším replikám scény (průměr rozdílů podobností). Je-li to
    /// týž člověk, podobají se každé dřívější replice zhruba stejně (rozdíl ~0,03); jsou-li to dva lidé,
    /// replikám jednoho z nich se jeden podobá víc (rozdíl ~0,15). Průměr přes víc replik je stálejší
    /// než samotná podobnost dvou replik, kterou ve filmu ovlivní hudba a ruch.
    static func contrast(_ a: [Float]?, _ b: [Float]?, earlier: [[Float]]) -> (value: Float, count: Int)? {
        var differences: [Float] = []
        for print in earlier {
            guard let toA = similarity(a, print), let toB = similarity(b, print),
                  max(toA, toB) >= 0.45, toA < 0.9999, toB < 0.9999 else { continue }
            differences.append(abs(toA - toB))
        }
        guard !differences.isEmpty else { return nil }
        return (differences.reduce(0, +) / Float(differences.count), differences.count)
    }

    /// Stejný člověk? `earlier`: otisky dřívějších replik scény.
    static func person(_ a: [Float]?, _ b: [Float]?, earlier: [[Float]] = []) -> Person? {
        guard let value = similarity(a, b) else { return nil }
        if value < differentBelow { return .different }
        let contrast = contrast(a, b, earlier: earlier)
        if let contrast, contrast.value >= 0.1, value < 0.75 { return .different }
        if value > sameAbove { return .same }
        if let contrast, contrast.count >= 2, contrast.value <= 0.04, value >= 0.55 { return .same }
        return nil
    }

    /// Podobnost hlasu s předchozí a následující replikou (diagnostika).
    private(set) var similarities: (previous: Float?, next: Float?) = (nil, nil)
    /// Rozdíl podobností k dřívějším replikám (`contrast`) vůči předchozí replice (diagnostika).
    private(set) var previousContrast: Float?

    /// Odkud je poslední odhad (diagnostika v přehrávači).
    enum Source: String, Sendable {
        case label = "popisek", voice = "hlas", reply = "odpověď", vocative = "oslovení", next = "kdo odpoví"
    }
    private(set) var speakerSource: Source?
    private(set) var addresseeSource: Source?

    /// Rychlá odpověď: do takové pauzy se další replika bere jako reakce na předchozí.
    static let replyGap = 2.5
    static let voicedReplyGap = 8.0

    init(cast: CastGenders = CastGenders()) {
        self.cast = cast
    }

    mutating func reset() { previous = nil }

    /// Nápověda pro skupinu titulků (jedna věta); zároveň si ji zapamatuje pro další repliku.
    /// - `voice`: rod z hlasu této repliky; `next`: rod z hlasu hned následující repliky (kdo odpovídá,
    ///   bývá oslovený).
    /// - `voicePrint`, `nextPrint`: otisky hlasu této a následující repliky; rozliší dva lidi stejného rodu.
    mutating func hint(for group: [SubtitleCue], voice: Gender? = nil, voicePrint: [Float]? = nil,
                       next: Gender? = nil, nextPrint: [Float]? = nil) -> GenderHint {
        similarities = (Self.similarity(voicePrint, previous?.voicePrint), Self.similarity(voicePrint, nextPrint))
        previousContrast = Self.contrast(voicePrint, previous?.voicePrint, earlier: earlierPrints)?.value
        guard let first = group.first, let last = group.last else {
            speakerSource = nil
            addresseeSource = nil
            return GenderHint()
        }
        let text = SubtitleText.flatten(SubtitleText.normalize(group.map(\.text).joined(separator: "\n")))
        // Dialog dvou mluvčích v jednom titulku: kdo je kdo, se neví.
        let lines = SubtitleText.normalize(first.text).split(whereSeparator: \.isNewline)
        if group.count == 1, lines.dropFirst().contains(where: { SubtitleText.isDialogLine(String($0)) }) {
            previous = nil
            speakerSource = nil
            addresseeSource = nil
            return GenderHint()
        }
        // Mluvčí poznaní z hlasu, kteří se střídají, spolu mluví i po delší pauze.
        let voiced = voice != nil && previous?.speakerCertain == true
        let gap = voiced ? Self.voicedReplyGap : Self.replyGap
        let isReply = previous.map { first.start - $0.end <= gap && first.start >= $0.end - 1 } ?? false
        let vocative = vocatives(in: text)

        // Popisek je jistý, hlas skoro jistý, odpověď na oslovení jen odhad.
        var speaker = label(in: text)
        speakerSource = speaker != nil ? .label : nil
        if speaker == nil, let voice {
            speaker = voice
            speakerSource = .voice
        }
        if speaker == nil, isReply, let previous, previous.addressee != nil,
           previous.addresseeName.map({ !vocative.names.contains($0) }) ?? true {
            // Na oslovení odpovídá oslovený.
            speaker = previous.addressee
            speakerSource = .reply
        }
        let speakerCertain = speakerSource == .label || speakerSource == .voice
        var addressee = vocative.gender
        var addresseeCertain = addressee != nil
        addresseeSource = addressee != nil ? .vocative : nil
        if addressee == nil, isReply, vocative.names.isEmpty, let previous, let previousSpeaker = previous.speaker {
            if let speaker, speaker == previousSpeaker, speakerCertain, previous.speakerCertain,
               Self.person(voicePrint, previous.voicePrint, earlier: earlierPrints) == .different {
                // Dva lidé stejného rodu (podle otisku hlasu): odpovídá se tomu, kdo mluvil předtím.
                // Jisté jen při zřetelně jiném hlase; šepot nebo citově zabarvená řeč téhož člověka
                // vychází „jiný“ jen podle srovnání s dřívějšími replikami, a pak by dostal rod sám sebe.
                addressee = previousSpeaker
                addresseeCertain = (Self.similarity(voicePrint, previous.voicePrint) ?? 1) < Self.differentBelow
            } else if let speaker, speaker == previousSpeaker, speakerCertain, previous.speakerCertain {
                // Mluví dál stejný člověk: oslovuje pořád stejného.
                addressee = previous.addressee
                addresseeCertain = previous.addresseeCertain
            } else {
                // Rozhovor dvou: odpovídá se tomu, kdo mluvil předtím.
                addressee = previousSpeaker
                addresseeCertain = previous.speakerCertain && speakerCertain && speaker != previousSpeaker
            }
            addresseeSource = addressee != nil ? .reply : nil
        }
        if addressee == nil, vocative.names.isEmpty, speakerCertain, let speaker, let next,
           next != speaker || Self.person(nextPrint, voicePrint, earlier: earlierPrints) == .different {
            // Hned odpovídá jiný hlas (jiného rodu, nebo podle otisku jiný člověk): k němu replika mířila.
            addressee = next
            addresseeCertain = true
            addresseeSource = .next
        }
        if let earlier = previous?.voicePrint { earlierPrints = Array((earlierPrints + [earlier]).suffix(6)) }
        previous = Previous(end: last.end, speaker: speaker, addressee: addressee,
                            addresseeName: vocative.names.count == 1 ? vocative.names.first : nil,
                            speakerCertain: speakerCertain, addresseeCertain: addresseeCertain,
                            voicePrint: speakerSource == .voice ? voicePrint : nil,
                            text: String(text.prefix(24)))
        return GenderHint(speaker: speaker, addressee: addressee, speakerCertain: speakerCertain,
                          addresseeCertain: addresseeCertain)
    }

    // MARK: Rozpoznání

    /// Popisek mluvčího pro neslyšící na začátku repliky: „HELEN:“, „WOMAN:“, „MAN 2:“.
    func label(in text: String) -> Gender? {
        guard let match = text.range(of: #"^[A-Z][A-Z0-9 .'’\-]{0,24}:"#, options: .regularExpression),
              !text[match].contains(where: \.isLowercase) else { return nil }
        let words = text[match].dropLast().split(separator: " ").map { $0.lowercased() }
        for word in words {
            if let gender = cast.gender(of: word) ?? Self.titles[word] { return gender }
        }
        return nil
    }

    /// Oslovení v replice: samostatný úsek mezi interpunkcí, který tvoří jen jméno postavy nebo
    /// oslovení s rodem („Helen, …“, „…, sir.“, „Yes, my lady.“). Víc oslovených = bez nápovědy rodu
    /// (množné číslo řeší kontext předchozí repliky).
    func vocatives(in text: String) -> (gender: Gender?, names: [String]) {
        var genders: [Gender] = []
        var names: [String] = []
        // Tečka za zkratkou titulu nedělí větu („Mr. Smith is here.“).
        let text = text.replacingOccurrences(of: #"\b(Mr|Mrs|Ms|Dr|St)\."#, with: "$1", options: .regularExpression)
        let clauses = text.split { ",.!?;:…\"“”„".contains($0) }
        for clause in clauses {
            let words = clause.split(separator: " ").map(String.init)
            guard (1...4).contains(words.count) else { continue }
            var gender: Gender?
            var name: String?
            var valid = true
            for word in words {
                let lower = word.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "'’-"))
                if let cast = cast.gender(of: lower), word.first?.isUppercase == true {
                    gender = cast
                    name = lower
                } else if let title = Self.titles[lower] {
                    gender = gender ?? title
                } else if !Self.fillers.contains(lower) {
                    valid = false
                    break
                }
            }
            guard valid, let gender else { continue }
            genders.append(gender)
            names.append(name ?? "")
        }
        let named = names.filter { !$0.isEmpty }
        // Jeden oslovený (i opakovaně: „Yes, sir. Thank you, sir.“), jinak bez nápovědy.
        guard Set(genders).count == 1, Set(named).count <= 1 else { return (nil, named) }
        return (genders.first, named)
    }

    /// Oslovení a popisky s jasným rodem.
    static let titles: [String: Gender] = [
        "sir": .male, "mister": .male, "mr": .male, "lord": .male, "king": .male, "prince": .male,
        "sire": .male, "uncle": .male, "brother": .male, "son": .male, "boy": .male, "lad": .male,
        "man": .male, "dad": .male, "daddy": .male, "father": .male, "grandpa": .male, "grandfather": .male,
        "husband": .male, "gentleman": .male, "sonny": .male, "bro": .male, "dude": .male,
        "ma'am": .female, "ma’am": .female, "madam": .female, "madame": .female, "mrs": .female,
        "miss": .female, "ms": .female, "lady": .female, "queen": .female, "princess": .female,
        "aunt": .female, "auntie": .female, "sister": .female, "daughter": .female, "girl": .female,
        "lass": .female, "woman": .female, "mom": .female, "mommy": .female, "mum": .female,
        "mummy": .female, "mother": .female, "grandma": .female, "grandmother": .female, "wife": .female,
        "missus": .female,
    ]

    /// Slova, která oslovení doprovázejí, ale rod neurčují.
    static let fillers: Set<String> = [
        "oh", "hey", "hi", "hello", "yes", "no", "dear", "my", "sweet", "poor", "young", "little", "old",
        "good", "dr", "doctor", "captain", "general", "officer", "please", "thanks", "thank", "you", "come",
        "on", "well", "okay", "ok", "wait", "listen", "look", "god", "dearest", "beloved", "noble",
    ]
}

/// Co se zjistilo o replikách jednoho přehrávání (podle konce repliky). Živý překlad a předpřeklad se
/// u sousedních replik střídají, tak aby navazovaly na stejné údaje.
final class SpeakerMemory: @unchecked Sendable {
    private let lock = NSLock()
    /// Podle textu poslední repliky skupiny: časy titulků z přehrávače se můžou drobně lišit od času
    /// v souboru (a mezi voláními), text ne.
    private var records: [String: [SpeakerTracker.Previous]] = [:]
    private var count = 0

    private static func key(_ text: String) -> String {
        SubtitleText.flatten(text).lowercased().filter { $0.isLetter || $0.isNumber }
    }

    func store(_ record: SpeakerTracker.Previous, text: String) {
        lock.withLock {
            if count > 2000 {
                records.removeAll()
                count = 0
            }
            let key = Self.key(text)
            var list = records[key, default: []].filter { abs($0.end - record.end) > 3 }
            list.append(record)
            records[key] = list
            count += 1
        }
    }

    /// Záznam repliky s tímto textem, která končí nejblíž `end` (do 3 s).
    func record(text: String, near end: Double) -> SpeakerTracker.Previous? {
        lock.withLock {
            records[Self.key(text)]?.filter { abs($0.end - end) <= 3 }.min { abs($0.end - end) < abs($1.end - end) }
        }
    }

    /// Otisky hlasu nejvýš šesti replik scény před `end` (do 60 s).
    func earlierPrints(before end: Double) -> [[Float]] {
        lock.withLock {
            records.values.joined()
                .filter { $0.end < end - 0.05 && $0.end > end - 60 && $0.voicePrint != nil }
                .sorted { $0.end < $1.end }
                .suffix(6)
                .compactMap(\.voicePrint)
        }
    }
}
