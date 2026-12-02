import Accelerate
import CoreML
import Foundation
import Observation

/// Offline překlad titulků malým modelem OPUS-MT (MarianMT, angličtina → čeština) v Core ML.
/// Model se stahuje z vydání v repozitáři (~100 MB) a běží celý v zařízení.
@MainActor
@Observable
final class OfflineModelStore {
    static let shared = OfflineModelStore()

    /// Velikost modelu: menší (váhy int8) nebo přesnější (fp16).
    enum Variant: String, CaseIterable, Identifiable {
        case standard, precise, big, bigPrecise
        var id: String { rawValue }

        var name: String {
            switch self {
            case .standard: "Malý (asi 110 MB)"
            case .precise: "Malý přesnější (asi 210 MB)"
            case .big: "Velký, CZ i SK (asi 300 MB)"
            case .bigPrecise: "Velký přesnější, CZ i SK (asi 590 MB)"
            }
        }

        /// Krátký název pro zobrazení staženého modelu.
        var shortName: String {
            switch self {
            case .standard: "Malý"
            case .precise: "Malý přesnější"
            case .big: "Velký"
            case .bigPrecise: "Velký přesnější"
            }
        }

        /// Velký model umí i slovenštinu.
        var languages: [String] { self == .big || self == .bigPrecise ? ["cs", "sk"] : ["cs"] }

        var url: URL {
            let tag = switch self {
            case .standard: "opus-mt-en-cs-v2"
            case .precise: "opus-mt-en-cs-v2-fp16"
            case .big: "opus-mt-tc-big-en-ces-slk-v1"
            case .bigPrecise: "opus-mt-tc-big-en-ces-slk-v1-fp16"
            }
            return URL(string: "https://github.com/AnrielK/Fuze/releases/download/\(tag)/model.tar")!
        }
    }

    private nonisolated static var variantFile: URL { directory.appending(path: "variant.txt") }

    /// Verze balíčku; 2 = dekodér zpracuje víc variant překladu naráz.
    static let currentVersion = 2

    /// Která verze je stažená.
    private(set) var installedVariant: Variant? = OfflineModelStore.readVariant().variant
    private(set) var installedVersion = OfflineModelStore.readVariant().version

    /// Starší balíček funguje, ale výběr variant je s ním pomalejší.
    var isOutdated: Bool { installedVariant != nil && installedVersion < Self.currentVersion }

    private static func readVariant() -> (variant: Variant?, version: Int) {
        guard FileManager.default.fileExists(atPath: directory.appending(path: "tokenizer.json").path) else { return (nil, 0) }
        let raw = (try? String(contentsOf: variantFile, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let parts = raw.split(separator: "|")
        let variant = parts.first.flatMap { Variant(rawValue: String($0)) } ?? .standard
        let version = parts.count > 1 ? Int(parts[1]) ?? 1 : 1
        return (variant, version)
    }
    nonisolated static var directory: URL {
        URL.applicationSupportDirectory.appending(path: "Models/opus-mt-en-cs", directoryHint: .isDirectory)
    }

    var isInstalled: Bool { installedVariant != nil }
    private(set) var progress: Double?
    var error: String?

    @ObservationIgnored private var observation: NSKeyValueObservation?

    func download(_ variant: Variant = .standard) async {
        guard progress == nil else { return }
        progress = 0
        error = nil
        defer {
            progress = nil
            observation = nil
        }
        do {
            let (file, response) = try await URLSession.shared.download(from: variant.url, delegate: ProgressDelegate { [weak self] value in
                Task { @MainActor in self?.progress = value }
            })
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
            let target = Self.directory
            try? FileManager.default.removeItem(at: target)
            try await Task.detached { try TarReader.extract(file, to: target) }.value
            try? FileManager.default.removeItem(at: file)
            try? "\(variant.rawValue)|\(Self.currentVersion)".write(to: Self.variantFile, atomically: true, encoding: .utf8)
            installedVariant = variant
            installedVersion = Self.currentVersion
            await OfflineTranslator.shared.unload()
        } catch {
            self.error = error.localizedDescription
        }
    }

    func remove() async {
        await OfflineTranslator.shared.unload()
        try? FileManager.default.removeItem(at: Self.directory)
        installedVariant = nil
    }

    var sizeOnDisk: Int64 {
        let enumerator = FileManager.default.enumerator(at: Self.directory, includingPropertiesForKeys: [.fileSizeKey])
        var total: Int64 = 0
        while let url = enumerator?.nextObject() as? URL {
            total += Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        return total
    }
}

/// Hlásí průběh stahování.
private final class ProgressDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let onProgress: (Double) -> Void
    private var observation: NSKeyValueObservation?

    init(_ onProgress: @escaping (Double) -> Void) {
        self.onProgress = onProgress
    }

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        observation = task.progress.observe(\.fractionCompleted) { [onProgress] progress, _ in
            onProgress(progress.fractionCompleted)
        }
    }
}

/// Rozbalí archiv tar (ustar): složky a běžné soubory.
enum TarReader {
    static func extract(_ archive: URL, to destination: URL) throws {
        let handle = try FileHandle(forReadingFrom: archive)
        defer { try? handle.close() }
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        while true {
            guard let header = try handle.read(upToCount: 512), header.count == 512 else { break }
            if header.allSatisfy({ $0 == 0 }) { break }
            func field(_ offset: Int, _ length: Int) -> String {
                let bytes = header[offset..<offset + length].prefix { $0 != 0 }
                return String(decoding: bytes, as: UTF8.self)
            }
            var name = field(0, 100)
            let prefix = field(345, 155)
            if !prefix.isEmpty { name = prefix + "/" + name }
            let size = Int(field(124, 12).trimmingCharacters(in: .whitespaces), radix: 8) ?? 0
            let type = header[156]
            let padded = (size + 511) / 512 * 512
            // Bezpečnost: žádné cesty mimo cílovou složku.
            guard !name.contains(".."), !name.hasPrefix("/") else {
                _ = try handle.read(upToCount: padded)
                continue
            }
            let url = destination.appending(path: name)
            switch type {
            case UInt8(ascii: "5"):
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                if padded > 0 { _ = try handle.read(upToCount: padded) }
            case 0, UInt8(ascii: "0"):
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                let data = size > 0 ? (try handle.read(upToCount: size) ?? Data()) : Data()
                try data.write(to: url)
                let rest = padded - size
                if rest > 0 { _ = try handle.read(upToCount: rest) }
            default:
                if padded > 0 { _ = try handle.read(upToCount: padded) }
            }
        }
    }
}

/// Tokenizace SentencePiece (unigram) a hladové dekódování MarianMT přes Core ML.
actor OfflineTranslator {
    static let shared = OfflineTranslator()

    private struct Tokenizer: Decodable {
        let pieces: [[PieceValue]]
        let vocab: [String: Int]
        let pad: Int
        let eos: Int
        let unk: Int
        let srcLength: Int
        let decLength: Int
        /// Značky cílového jazyka u vícejazyčných modelů („cs“ → id >>ces<<).
        let targets: [String: Int]?
        /// Oddělený slovník cílového jazyka (tc-big).
        let targetVocab: [String: Int]?
    }

    /// Prvek pole `[kus, skóre]`.
    private enum PieceValue: Decodable {
        case text(String)
        case number(Double)

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let value = try? container.decode(Double.self) { self = .number(value) } else {
                self = .text(try container.decode(String.self))
            }
        }
    }

    private var encoder: MLModel?
    private var decoder: MLModel?
    private var scores: [String: Double] = [:]
    private var vocab: [String: Int] = [:]
    private var inverse: [Int: String] = [:]
    private var maxPieceLength = 1
    private var unkScore = -100.0
    private var pad = 0, eos = 0, unk = 1, srcLength = 64, decLength = 96
    private var cache: [String: String] = [:]
    private var targets: [String: Int] = [:]
    private var target = "cs"

    /// Jazyky, do kterých model umí překládat.
    func supportedTargets() throws -> [String] {
        try load()
        return targets.isEmpty ? ["cs"] : targets.keys.sorted()
    }

    func unload() {
        encoder = nil
        decoder = nil
        cache = [:]
    }

    private func load() throws {
        guard encoder == nil else { return }
        let directory = OfflineModelStore.directory
        let data = try Data(contentsOf: directory.appending(path: "tokenizer.json"))
        let tokenizer = try JSONDecoder().decode(Tokenizer.self, from: data)
        var scores: [String: Double] = [:]
        for entry in tokenizer.pieces {
            if entry.count == 2, case .text(let piece) = entry[0], case .number(let score) = entry[1] {
                scores[piece] = score
            }
        }
        self.scores = scores
        maxPieceLength = scores.keys.map { $0.unicodeScalars.count }.max() ?? 1
        unkScore = (scores.values.min() ?? 0) - 10
        vocab = tokenizer.vocab
        inverse = Dictionary((tokenizer.targetVocab ?? tokenizer.vocab).map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        targets = tokenizer.targets ?? [:]
        pad = tokenizer.pad
        eos = tokenizer.eos
        unk = tokenizer.unk
        srcLength = tokenizer.srcLength
        decLength = tokenizer.decLength
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .all
        encoder = try MLModel(contentsOf: directory.appending(path: "Encoder.mlmodelc"), configuration: configuration)
        decoder = try MLModel(contentsOf: directory.appending(path: "Decoder.mlmodelc"), configuration: configuration)
    }

    /// Tykání (-1) nebo vykání (+1) v aktuální scéně; 0 = zatím nevíme.
    private var sceneFormality = 0
    private let beamWidth = 4

    /// Přeloží repliku. Z několika variant (beam search) vybere tu, která drží v dané scéně
    /// stejné oslovení (tykání/vykání) jako předchozí repliky.
    func translate(_ text: String, to language: String = "cs", newScene: Bool = false) throws -> String {
        if newScene { sceneFormality = 0 }
        if language != target {
            target = language
            cache = [:]
        }
        // Dva řádky titulků bývají jedna věta, překládají se spolu.
        let source = text.split(whereSeparator: \.isNewline).joined(separator: " ")
        if let hit = cache[source] {
            remember(Formality.of(hit))
            return hit
        }
        try load()
        guard let encoder, let decoder else { throw CocoaError(.fileNoSuchFile) }

        let ids = encode(source)
        let inputIDs = try MLMultiArray(shape: [1, NSNumber(value: srcLength)], dataType: .int32)
        let mask = try MLMultiArray(shape: [1, NSNumber(value: srcLength)], dataType: .int32)
        for i in 0..<srcLength {
            inputIDs[i] = NSNumber(value: i < ids.count ? ids[i] : pad)
            mask[i] = NSNumber(value: i < ids.count ? 1 : 0)
        }
        let encoded = try encoder.prediction(from: MLDictionaryFeatureProvider(dictionary: [
            "input_ids": inputIDs, "attention_mask": mask,
        ]))
        guard let hidden = encoded.featureValue(for: "hidden")?.multiArrayValue else { throw CocoaError(.coderReadCorrupt) }

        let candidates = try beamSearch(decoder: decoder, hidden: hidden, mask: mask)
        let texts = candidates.map { decode($0.tokens) }
        let chosen = choose(texts, scores: candidates.map(\.score))
        cache[source] = chosen
        remember(Formality.of(chosen))
        return chosen
    }

    // MARK: Oslovení

    private enum Formality {
        static let formal: Set<String> = ["vy", "vás", "vám", "vámi", "váš", "vaše", "vašeho", "vašemu", "vaší",
                                          "vaši", "vašich", "vašim", "vašimi", "vašem", "jste", "byste"]
        static let informal: Set<String> = ["ty", "tě", "tebe", "tobě", "tebou", "tvůj", "tvoje", "tvá", "tvé",
                                            "tvého", "tvému", "tvým", "tvými", "tvých", "tvou", "tvoji", "jsi", "bys"]

        /// +1 vykání, -1 tykání, 0 nepoznáno.
        static func of(_ text: String) -> Int {
            let words = text.lowercased().split { !$0.isLetter }.map(String.init)
            let f = words.filter(formal.contains).count
            let i = words.filter(informal.contains).count
            return f > i ? 1 : (i > f ? -1 : 0)
        }
    }

    private func remember(_ formality: Int) {
        guard formality != 0 else { return }
        sceneFormality = max(-3, min(3, sceneFormality + formality))
    }

    /// Nejlepší varianta, která neodporuje oslovení ve scéně, pokud není o moc horší.
    private func choose(_ texts: [String], scores: [Double]) -> String {
        guard let best = texts.first else { return "" }
        // Oslovení musí být ve scéně jasné (aspoň dvě repliky), jinak se nic nemění.
        let wanted = sceneFormality >= 2 ? 1 : (sceneFormality <= -2 ? -1 : 0)
        guard wanted != 0, Formality.of(best) == -wanted else { return best }
        let bestWords = best.split(separator: " ").count
        for (text, score) in zip(texts, scores).dropFirst() {
            // Jen skoro stejně dobrá varianta, která nic nevynechá (jinak by třeba
            // „Nehýbejte se!“ nahradilo celé „Nehýbej se, polož tu zbraň.“).
            guard scores[0] - score < 0.25, text.split(separator: " ").count >= bestWords - 1 else { continue }
            if Formality.of(text) == wanted { return text }
        }
        return best
    }

    // MARK: Beam search

    private struct Beam {
        var tokens: [Int]
        var logProb: Double
        /// Skóre normalizované délkou (jako `length_penalty = 1` v transformers).
        var score: Double { logProb / Double(max(tokens.count, 1)) }
    }

    /// Kolik paprsků zvládne dekodér naráz (starší model jen 1).
    private var decoderBatch: Int {
        let shape = decoder?.modelDescription.inputDescriptionsByName["decoder_input_ids"]?.multiArrayConstraint?.shape
        return shape?.first?.intValue ?? 1
    }

    private func beamSearch(decoder: MLModel, hidden: MLMultiArray, mask: MLMultiArray) throws -> [Beam] {
        let batch = decoderBatch
        let width = beamWidth
        let hiddenCount = hidden.count
        // Výstup kodéru a maska se zopakují pro každý řádek dávky.
        let tiledHidden = try MLMultiArray(shape: [NSNumber(value: batch), NSNumber(value: srcLength),
                                                   NSNumber(value: hiddenCount / srcLength)], dataType: .float32)
        let tiledMask = try MLMultiArray(shape: [NSNumber(value: batch), NSNumber(value: srcLength)], dataType: .int32)
        // Výstup kodéru se převede na souvislé pole (Core ML může mít řádky zarovnané).
        let channels = hiddenCount / srcLength
        var flat = [Float](repeating: 0, count: hiddenCount)
        let strides = hidden.strides.map(\.intValue)
        if hidden.dataType == .float32, strides.count == 3 {
            let pointer = hidden.dataPointer.assumingMemoryBound(to: Float.self)
            for position in 0..<srcLength {
                for channel in 0..<channels {
                    flat[position * channels + channel] = pointer[position * strides[1] + channel * strides[2]]
                }
            }
        } else {
            for position in 0..<srcLength {
                for channel in 0..<channels {
                    flat[position * channels + channel] = hidden[[0, NSNumber(value: position), NSNumber(value: channel)]].floatValue
                }
            }
        }
        let target = tiledHidden.dataPointer.assumingMemoryBound(to: Float.self)
        for row in 0..<batch {
            flat.withUnsafeBufferPointer { (target + row * hiddenCount).update(from: $0.baseAddress!, count: hiddenCount) }
            for i in 0..<srcLength { tiledMask[row * srcLength + i] = mask[i] }
        }
        let decoderIDs = try MLMultiArray(shape: [NSNumber(value: batch), NSNumber(value: decLength)], dataType: .int32)
        let index = try MLMultiArray(shape: [1], dataType: .int32)

        var beams = [Beam(tokens: [], logProb: 0)]
        var finished: [Beam] = []
        for step in 0..<(decLength - 1) {
            index[0] = NSNumber(value: step)
            var expansions: [Beam] = []
            // Paprsky se zpracují po dávkách podle velikosti dekodéru.
            var offset = 0
            while offset < beams.count {
                let chunk = Array(beams[offset..<min(offset + batch, beams.count)])
                for row in 0..<batch {
                    let tokens = chunk[min(row, chunk.count - 1)].tokens
                    for t in 0..<decLength {
                        let value = t == 0 ? pad : (t - 1 < tokens.count ? tokens[t - 1] : pad)
                        decoderIDs[row * decLength + t] = NSNumber(value: value)
                    }
                }
                let result = try decoder.prediction(from: MLDictionaryFeatureProvider(dictionary: [
                    "decoder_input_ids": decoderIDs, "encoder_hidden_states": tiledHidden,
                    "encoder_attention_mask": tiledMask, "index": index,
                ]))
                guard let logits = result.featureValue(for: "logits")?.multiArrayValue else { break }
                // Řádky výstupu mohou mít zarovnání (stride větší než velikost slovníku).
                let vocabSize = logits.shape.last?.intValue ?? logits.count / batch
                for (row, beam) in chunk.enumerated() {
                    for (token, logProb) in topLogProbs(logits, row: row, vocabSize: vocabSize, k: width) {
                        expansions.append(Beam(tokens: beam.tokens + [token], logProb: beam.logProb + logProb))
                    }
                }
                offset += batch
            }
            expansions.sort { $0.logProb > $1.logProb }
            beams = []
            for candidate in expansions {
                if candidate.tokens.last == eos {
                    finished.append(Beam(tokens: Array(candidate.tokens.dropLast()), logProb: candidate.logProb))
                } else {
                    beams.append(candidate)
                }
                if beams.count == width { break }
            }
            // Hotovo, když je dost dokončených variant a žádný otevřený paprsek už nemůže být lepší.
            // Stejné pravidlo jako transformers (early_stopping = false).
            if finished.count >= width {
                let worstKept = finished.map(\.score).sorted(by: >)[width - 1]
                let bestOpen = beams.first.map { $0.logProb / Double(step + 1) } ?? -.infinity
                if bestOpen <= worstKept { break }
            }
            if beams.isEmpty { break }
        }
        if finished.isEmpty { finished = beams }
        return finished.sorted { $0.score > $1.score }
    }

    /// `k` nejpravděpodobnějších tokenů v řádku (log-softmax), bez výplně.
    private func topLogProbs(_ logits: MLMultiArray, row: Int, vocabSize: Int, k: Int) -> [(Int, Double)] {
        var values = [Float](repeating: 0, count: vocabSize)
        let rowStride = logits.strides.first?.intValue ?? vocabSize
        let columnStride = logits.strides.last?.intValue ?? 1
        if logits.dataType == .float32 {
            let pointer = logits.dataPointer.assumingMemoryBound(to: Float.self) + row * rowStride
            if columnStride == 1 {
                values = Array(UnsafeBufferPointer(start: pointer, count: vocabSize))
            } else {
                for i in 0..<vocabSize { values[i] = pointer[i * columnStride] }
            }
        } else {
            for i in 0..<vocabSize {
                values[i] = logits[[NSNumber(value: row), NSNumber(value: i)]].floatValue
            }
        }
        if pad < vocabSize { values[pad] = -.infinity }
        var maxValue: Float = 0
        vDSP_maxv(values, 1, &maxValue, vDSP_Length(vocabSize))
        var shifted = [Float](repeating: 0, count: vocabSize)
        var negMax = -maxValue
        vDSP_vsadd(values, 1, &negMax, &shifted, 1, vDSP_Length(vocabSize))
        var count = Int32(vocabSize)
        var exps = [Float](repeating: 0, count: vocabSize)
        vvexpf(&exps, shifted, &count)
        var sum: Float = 0
        vDSP_sve(exps, 1, &sum, vDSP_Length(vocabSize))
        let logSum = Double(maxValue) + log(Double(sum))
        // Výběr k největších bez řazení celého slovníku.
        var top: [(Int, Float)] = []
        for (i, value) in values.enumerated() where value > (top.count < k ? -.infinity : top[k - 1].1) {
            top.append((i, value))
            top.sort { $0.1 > $1.1 }
            if top.count > k { top.removeLast() }
        }
        return top.map { ($0.0, Double($0.1) - logSum) }
    }

    /// Unigram Viterbi nad kusy SentencePiece (stejně jako kontrola v převodním skriptu).
    private func encode(_ text: String) -> [Int] {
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
        // Vícejazyčný model dostane na začátek značku cílového jazyka.
        let prefix = (targets[target] ?? targets["cs"]).map { [$0] } ?? []
        return Array((prefix + ids.reversed()).prefix(srcLength - 1)) + [eos]
    }

    private func decode(_ ids: [Int]) -> String {
        ids.filter { $0 != pad && $0 != eos && $0 != unk }
            .compactMap { inverse[$0] }
            .joined()
            .replacingOccurrences(of: "\u{2581}", with: " ")
            .trimmingCharacters(in: .whitespaces)
    }
}
