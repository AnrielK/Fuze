import Foundation

/// Tokenizace SentencePiece (unigram, Viterbi) a převod id zpátky na text, jak je potřebuje MarianMT.
/// Stejný algoritmus jako kontrola v `scripts/convert_opus_mt.py`.
struct SentencePiece: Sendable {
    let scores: [String: Double]
    let vocab: [String: Int]
    let inverse: [Int: String]
    let pad: Int, eos: Int, unk: Int
    let maxPieceLength: Int
    let unkScore: Double

    init(scores: [String: Double], vocab: [String: Int], targetVocab: [String: Int]? = nil,
         pad: Int, eos: Int, unk: Int) {
        self.scores = scores
        self.vocab = vocab
        inverse = Dictionary((targetVocab ?? vocab).map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        self.pad = pad
        self.eos = eos
        self.unk = unk
        maxPieceLength = scores.keys.map { $0.unicodeScalars.count }.max() ?? 1
        unkScore = (scores.values.min() ?? 0) - 10
    }

    /// Id kusů textu; `prefix` (značka cílového jazyka) a `extra` (značky rodu a oslovení) na začátek,
    /// EOS na konec, nejvýš `maxLength`.
    func encode(_ text: String, prefix: Int? = nil, extra: [Int] = [], maxLength: Int) -> [Int] {
        let normalized = text.precomposedStringWithCompatibilityMapping
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let chars = Array(("\u{2581}" + normalized.replacingOccurrences(of: " ", with: "\u{2581}")).unicodeScalars)
        let n = chars.count
        var best = [Double](repeating: -.infinity, count: n + 1)
        var back = [(start: Int, piece: String?)](repeating: (0, nil), count: n + 1)
        best[0] = 0
        for end in 1...max(n, 1) where n > 0 {
            for length in 1...min(maxPieceLength, end) {
                let start = end - length
                guard best[start] > -.infinity else { continue }
                var view = String.UnicodeScalarView()
                view.append(contentsOf: chars[start..<end])
                let piece = String(view)
                var score = scores[piece]
                var chosen: String? = piece
                if score == nil {
                    guard length == 1 else { continue }
                    score = unkScore
                    chosen = nil
                }
                if best[start] + score! > best[end] {
                    best[end] = best[start] + score!
                    back[end] = (start, chosen)
                }
            }
        }
        var ids: [Int] = []
        var end = n
        while end > 0 {
            let (start, piece) = back[end]
            ids.append(piece.flatMap { vocab[$0] } ?? unk)
            end = start
        }
        let head = (prefix.map { [$0] } ?? []) + extra
        return Array((head + ids.reversed()).prefix(maxLength - 1)) + [eos]
    }

    func decode(_ ids: [Int]) -> String {
        ids.filter { $0 != pad && $0 != eos && $0 != unk }
            .compactMap { inverse[$0] }
            .joined()
            .replacingOccurrences(of: "\u{2581}", with: " ")
            .trimmingCharacters(in: .whitespaces)
    }
}

/// Tykání a vykání v českém překladu.
enum Formality {
    /// Jednoznačné tvary vykání. „jste“ a „byste“ můžou být i množné číslo, proto jen spolu s ostatními.
    static let formal: Set<String> = ["vy", "vás", "vám", "vámi", "váš", "vaše", "vašeho", "vašemu", "vaší",
                                      "vaši", "vašich", "vašim", "vašimi", "vašem", "jste", "byste"]
    /// Tvary tykání. Chybí „ty“: bývá to i ukazovací zájmeno („ty věci“, „ty děti“).
    static let informal: Set<String> = ["tě", "tebe", "tobě", "tebou", "tvůj", "tvoje", "tvá", "tvé",
                                        "tvého", "tvému", "tvým", "tvými", "tvých", "tvou", "tvoji", "jsi", "bys"]

    /// +1 vykání, -1 tykání, 0 nepoznáno. `verbs`: i podle tvarů sloves („chápete“ × „chápeš“); ty
    /// bývají i množné číslo, proto jen když si oslovení vybral uživatel.
    static func of(_ text: String, verbs: Bool = false) -> Int {
        let words = text.lowercased().split { !$0.isLetter }.map(String.init)
        var f = words.filter(formal.contains).count
        var i = words.filter(informal.contains).count
        if verbs {
            f += words.filter { $0.count >= 4 && ["ete", "áte", "íte"].contains(where: $0.hasSuffix) }.count
            i += words.filter { $0.count >= 3 && $0.hasSuffix("š") && !notVerbs.contains($0) }.count
        }
        return f > i ? 1 : (i > f ? -1 : 0)
    }

    /// Slova na -š, která nejsou slovesa.
    private static let notVerbs: Set<String> = ["náš", "váš", "guláš", "koš", "taš", "tuš", "kokoš", "groš", "keš",
                                                "plyš", "puš", "baš", "aš", "kaš", "deš", "beš", "kuš", "myš", "veš"]

    /// Nejlepší varianta, která neodporuje oslovení ve scéně, pokud není o moc horší.
    /// `scene` je součet posledních replik (-3…+3); jasné je od ±2.
    /// `margin`: o kolik smí být varianta se správným oslovením horší (log. pravděpodobnost); s volbou
    /// v nastavení víc než podle scény.
    static func choose(_ texts: [String], scores: [Double], scene: Int, margin: Double = 0.25,
                       verbs: Bool = false) -> String {
        guard let best = texts.first else { return "" }
        let wanted = scene >= 2 ? 1 : (scene <= -2 ? -1 : 0)
        guard wanted != 0, of(best, verbs: verbs) == -wanted else { return best }
        let bestWords = best.split(separator: " ").count
        for (text, score) in zip(texts, scores).dropFirst() {
            // Jen skoro stejně dobrá varianta, která nic nevynechá (jinak by třeba
            // „Nehýbejte se!“ nahradilo celé „Nehýbej se, polož tu zbraň.“).
            guard scores[0] - score < margin, text.split(separator: " ").count >= bestWords - 1 else { continue }
            if of(text, verbs: verbs) == wanted { return text }
        }
        return best
    }
}
