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
        case standard, precise
        var id: String { rawValue }

        var name: String {
            switch self {
            case .standard: "Standardní (asi 110 MB)"
            case .precise: "Přesnější (asi 210 MB)"
            }
        }

        var url: URL {
            let tag = self == .standard ? "opus-mt-en-cs-v1" : "opus-mt-en-cs-v1-fp16"
            return URL(string: "https://github.com/AnrielK/Fuze/releases/download/\(tag)/model.tar")!
        }
    }

    private nonisolated static var variantFile: URL { directory.appending(path: "variant.txt") }

    /// Která verze je stažená.
    private(set) var installedVariant: Variant? = OfflineModelStore.readVariant()

    private static func readVariant() -> Variant? {
        guard FileManager.default.fileExists(atPath: directory.appending(path: "tokenizer.json").path) else { return nil }
        let raw = (try? String(contentsOf: variantFile, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        return raw.flatMap(Variant.init(rawValue:)) ?? .standard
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
            try? variant.rawValue.write(to: Self.variantFile, atomically: true, encoding: .utf8)
            installedVariant = variant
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
        inverse = Dictionary(tokenizer.vocab.map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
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

    func translate(_ text: String) throws -> String {
        // Dva řádky titulků bývají jedna věta, překládají se spolu.
        let source = text.split(whereSeparator: \.isNewline).joined(separator: " ")
        if let hit = cache[source] { return hit }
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

        let decoderIDs = try MLMultiArray(shape: [1, NSNumber(value: decLength)], dataType: .int32)
        for i in 0..<decLength { decoderIDs[i] = NSNumber(value: pad) }
        let index = try MLMultiArray(shape: [1], dataType: .int32)
        var output: [Int] = []
        for step in 0..<(decLength - 1) {
            index[0] = NSNumber(value: step)
            let result = try decoder.prediction(from: MLDictionaryFeatureProvider(dictionary: [
                "decoder_input_ids": decoderIDs, "encoder_hidden_states": hidden,
                "encoder_attention_mask": mask, "index": index,
            ]))
            guard let logits = result.featureValue(for: "logits")?.multiArrayValue else { break }
            let next = argmax(logits)
            if next == eos { break }
            output.append(next)
            decoderIDs[step + 1] = NSNumber(value: next)
        }
        let translated = decode(output)
        cache[source] = translated
        return translated
    }

    private func argmax(_ logits: MLMultiArray) -> Int {
        let count = logits.count
        var values = [Float](repeating: 0, count: count)
        switch logits.dataType {
        case .float32:
            let pointer = logits.dataPointer.bindMemory(to: Float.self, capacity: count)
            values = Array(UnsafeBufferPointer(start: pointer, count: count))
        default:
            for i in 0..<count { values[i] = logits[i].floatValue }
        }
        if pad < count { values[pad] = -.infinity }
        var maxValue: Float = 0
        var maxIndex: vDSP_Length = 0
        vDSP_maxvi(values, 1, &maxValue, &maxIndex, vDSP_Length(count))
        return Int(maxIndex)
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
        return Array(ids.reversed().prefix(srcLength - 1)) + [eos]
    }

    private func decode(_ ids: [Int]) -> String {
        ids.filter { $0 != pad && $0 != eos && $0 != unk }
            .compactMap { inverse[$0] }
            .joined()
            .replacingOccurrences(of: "\u{2581}", with: " ")
            .trimmingCharacters(in: .whitespaces)
    }
}
