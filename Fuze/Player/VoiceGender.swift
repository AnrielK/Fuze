import AVFoundation
import CoreML
import Foundation
import Libavcodec
import Libavformat
import Libavutil
import Libswresample
import Observation
import SoundAnalysis

/// Rozpoznání, jestli titulek říká muž, nebo žena: zvuk úseku titulku z mezipaměti mpv
/// (FFmpeg, 16 kHz mono) a model JaesungHuh/voice-gender-classifier (ECAPA-TDNN, MIT) v Core ML.
/// Model od verze 2 vrací i otisk hlasu (TaoRuijie/ECAPA-TDNN, MIT): podle něj se pozná, jestli dvě
/// repliky říká stejný člověk, i když jsou oba stejného rodu.
enum VoiceGenderSettings {
    static let key = "offlineVoiceGender"
    static var isEnabled: Bool { UserDefaults.standard.bool(forKey: key) }
}

// MARK: Model

@MainActor
@Observable
final class VoiceModelStore {
    static let shared = VoiceModelStore()
    static let url = URL(string: "https://github.com/AnrielK/Fuze/releases/download/voice-gender-v2/model.tar")!

    nonisolated static var directory: URL {
        OfflineModelStore.modelsDirectory.appending(path: "voice-gender", directoryHint: .isDirectory)
    }
    nonisolated static var modelURL: URL { directory.appending(path: "VoiceGender.mlmodelc") }
    nonisolated static var isInstalledOnDisk: Bool { FileManager.default.fileExists(atPath: modelURL.path) }

    /// Stažený model umí otisk hlasu (verze 2); starší jen rod.
    nonisolated static var hasVoicePrint: Bool {
        guard let data = try? Data(contentsOf: modelURL.appending(path: "metadata.json")),
              let text = String(data: data, encoding: .utf8) else { return false }
        return text.contains("\"embedding\"")
    }

    private(set) var isInstalled = VoiceModelStore.isInstalledOnDisk
    private(set) var isOutdated = VoiceModelStore.isInstalledOnDisk && !VoiceModelStore.hasVoicePrint
    private(set) var progress: Double? = nil
    var error: String? = nil

    func download() async {
        guard progress == nil else { return }
        progress = 0
        error = nil
        defer { progress = nil }
        do {
            let (file, response) = try await URLSession.shared.download(from: Self.url)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                throw NSError(domain: "Fuze", code: 4, userInfo: [NSLocalizedDescriptionKey:
                    "Model pro rozpoznání hlasu zatím není ke stažení."])
            }
            defer { try? FileManager.default.removeItem(at: file) }
            progress = 0.8
            // Kontrolní součet vedle archivu.
            let checksumURL = Self.url.appendingPathExtension("sha256")
            if let reply = try? await URLSession.shared.data(from: checksumURL),
               (reply.1 as? HTTPURLResponse)?.statusCode == 200,
               let expected = String(data: reply.0, encoding: .utf8)?.split(whereSeparator: \.isWhitespace).first?.lowercased(),
               expected.count == 64 {
                let actual = try await Task.detached { try OfflineModelStore.sha256(of: file) }.value
                guard actual == expected else {
                    throw NSError(domain: "Fuze", code: 5, userInfo: [NSLocalizedDescriptionKey:
                        "Stažený model je poškozený (nesouhlasí kontrolní součet)."])
                }
            }
            try await Task.detached {
                let manager = FileManager.default
                let staging = OfflineModelStore.modelsDirectory.appending(path: "voice-gender.staging")
                try? manager.removeItem(at: staging)
                try TarReader.extract(file, to: staging)
                try? manager.removeItem(at: Self.directory)
                try manager.moveItem(at: staging, to: Self.directory)
            }.value
            await VoiceClassifier.shared.unload()
            isInstalled = Self.isInstalledOnDisk
            isOutdated = isInstalled && !Self.hasVoicePrint
        } catch {
            self.error = error.localizedDescription
        }
    }

    func remove() async {
        await VoiceClassifier.shared.unload()
        try? FileManager.default.removeItem(at: Self.directory)
        isInstalled = false
        isOutdated = false
    }
}

actor VoiceClassifier {
    static let shared = VoiceClassifier()
    private var model: MLModel?
    /// Proč poslední rozpoznání selhalo (diagnostika).
    private(set) var lastError: String?

    func unload() { model = nil }

    /// Rod a jistota (0,5–1) pro vzorky 16 kHz mono a otisk hlasu (192 čísel, jednotková délka; jen
    /// model verze 2 a úsek aspoň 1 s); nil, když model chybí nebo je úsek moc krátký.
    func classify(_ samples: [Float]) async -> (gender: Gender, confidence: Double, voicePrint: [Float]?)? {
        guard samples.count >= 8_000 else {
            lastError = "úsek kratší než 0,5 s"
            return nil
        }
        guard VoiceModelStore.isInstalledOnDisk else {
            lastError = "model hlasu není stažený"
            return nil
        }
        do {
            if model == nil {
                let configuration = MLModelConfiguration()
                // Bez GPU: Metal s proměnnou délkou vstupu u tohoto modelu padá (MPSGraph, ExpandDims
                // při přidělování paměti). Na CPU a neural engine trvá úsek desítky milisekund.
                configuration.computeUnits = .cpuAndNeuralEngine
                model = try MLModel(contentsOf: VoiceModelStore.modelURL, configuration: configuration)
            }
            guard let model else { return nil }
            let clip = Array(samples.prefix(160_000))
            let input = try MLMultiArray(shape: [1, NSNumber(value: clip.count)], dataType: .float32)
            clip.withUnsafeBufferPointer { buffer in
                input.dataPointer.copyMemory(from: buffer.baseAddress!, byteCount: buffer.count * MemoryLayout<Float>.size)
            }
            let output = try await model.prediction(from: MLDictionaryFeatureProvider(dictionary: ["audio": input]))
            guard let probabilities = output.featureValue(for: "probabilities")?.multiArrayValue else {
                lastError = "model nevrátil pravděpodobnosti"
                return nil
            }
            lastError = nil
            let male = MultiArray.value(probabilities, [0, 0])
            let female = MultiArray.value(probabilities, [0, 1])
            var voicePrint: [Float]?
            if clip.count >= 16_000, let embedding = output.featureValue(for: "embedding")?.multiArrayValue {
                let values = (0..<embedding.count).map { Float(MultiArray.value(embedding, [0, $0])) }
                let length = values.reduce(0) { $0 + $1 * $1 }.squareRoot()
                if length > 0 { voicePrint = values.map { $0 / length } }
            }
            return female > male ? (.female, female, voicePrint) : (.male, male, voicePrint)
        } catch {
            lastError = "model: \(error.localizedDescription)"
            return nil
        }
    }
}

/// Rozpoznání hlasu pro jedno přehrávání.
final class VoiceAnalyzer: @unchecked Sendable {
    private let reader: AudioSnippetReader
    /// Pod touto jistotou se hlas nepoužije (hudba, víc lidí, šum).
    static let minimumConfidence = 0.8
    /// Výsledky podle času úseku: následující replika se rozpoznává dopředu a pak znovu.
    private let lock = NSLock()
    private var results: [String: Result] = [:]

    init(dump: @escaping AudioSnippetReader.Dump) {
        reader = AudioSnippetReader(dump: dump)
    }

    /// Výsledek rozpoznání jednoho úseku (i proč se nepovedlo; ukazuje ho diagnostika).
    struct Result: Sendable {
        enum Status: Sendable { case tooShort, noAudio(String), modelError(String), silence, noSpeech, uncertain, recognized }
        var status: Status
        var gender: Gender? = nil
        var confidence: Double? = nil
        /// Otisk hlasu (jen u jistého rozpoznání).
        var voicePrint: [Float]? = nil

        /// Rod, jen když je rozpoznání dost jisté.
        var recognized: Gender? {
            if case .recognized = status { return gender }
            return nil
        }

        var summary: String {
            let name = gender == .female ? "žena" : "muž"
            let percent = confidence.map { " \(Int(($0 * 100).rounded())) %" } ?? ""
            switch status {
            case .tooShort: return "hlas: krátký úsek"
            case .noAudio(let reason): return "hlas: zvuk nedostupný (\(reason))"
            case .modelError(let reason): return "hlas: chyba (\(reason))"
            case .silence: return "hlas: ticho"
            case .noSpeech: return "hlas: není řeč"
            case .uncertain: return "hlas: nejisté (\(name)\(percent))"
            case .recognized: return "hlas: \(name)\(percent)"
            }
        }
    }

    /// Rod mluvčího v úseku titulku (čas videa v sekundách).
    func gender(from start: Double, to end: Double) async -> Gender? {
        await analyze(from: start, to: end).recognized
    }

    func analyze(from start: Double, to end: Double) async -> Result {
        let key = String(format: "%.2f-%.2f", start, end)
        if let known = lock.withLock({ results[key] }) { return known }
        let result = await recognize(from: start, to: end)
        // Chyby mezipaměti se nepamatují (úsek tam může být později).
        if case .noAudio = result.status { return result }
        lock.withLock {
            if results.count > 500 { results.removeAll() }
            results[key] = result
        }
        return result
    }

    private func recognize(from start: Double, to end: Double) async -> Result {
        // Krátké repliky („Yes.“) mívají časy titulku těsně kolem slova; trochu se rozšíří.
        let short = end - start < 1.2
        let from = max(0, start - (short ? 0.25 : 0))
        let to = min(end + (short ? 0.25 : 0), from + 8)
        guard to - from >= 0.6 else { return Result(status: .tooShort) }
        let read = await reader.samples(from: from, to: to)
        guard let samples = read.samples else { return Result(status: .noAudio(read.error ?? "neznámá chyba")) }
        // Ticho nebo skoro ticho: nic k rozpoznání.
        let energy = samples.reduce(0) { $0 + $1 * $1 } / Float(max(samples.count, 1))
        guard energy > 1e-7 else { return Result(status: .silence) }
        // Hudbu a hluk by model hlasu s jistotou označil za muže; nejdřív se ověří, že jde o řeč.
        // Krátký úsek detektor řeči neumí posoudit (pod ním hudba přehluší slovo), tam se místo
        // něj chce vyšší jistota modelu hlasu.
        if !short, !SpeechDetector.isSpeech(samples) { return Result(status: .noSpeech) }
        guard let result = await VoiceClassifier.shared.classify(samples) else {
            return Result(status: .modelError(await VoiceClassifier.shared.lastError ?? "neznámá chyba"))
        }
        let needed = short ? 0.92 : Self.minimumConfidence
        let recognized = result.confidence >= needed
        return Result(status: recognized ? .recognized : .uncertain, gender: result.gender,
                      confidence: result.confidence, voicePrint: recognized ? result.voicePrint : nil)
    }
}

/// Je v úseku řeč? Vestavěný klasifikátor zvuků v iOS (SoundAnalysis) rozezná řeč od hudby a hluku.
enum SpeechDetector {
    private final class Observer: NSObject, SNResultsObserving {
        var speech: Double = 0
        /// Nejsilnější jiný zvuk (hudba, hluk, výbuch…).
        var other: Double = 0
        var analyzed = false
        func request(_ request: SNRequest, didProduce result: SNResult) {
            guard let result = result as? SNClassificationResult else { return }
            analyzed = true
            for item in result.classifications {
                if Self.speechLike.contains(item.identifier) {
                    speech = max(speech, item.confidence)
                } else {
                    other = max(other, item.confidence)
                }
            }
        }

        static let speechLike: Set<String> = ["speech", "whispering", "shout", "yell", "conversation",
                                              "narration_monologue", "male_speech_man_speaking",
                                              "female_speech_woman_speaking", "crying_sobbing", "laughter"]
    }

    static func isSpeech(_ samples: [Float], sampleRate: Double = 16_000) -> Bool {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = buffer.floatChannelData?[0],
              let request = try? SNClassifySoundRequest(classifierIdentifier: .version1) else { return true }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { channel.update(from: $0.baseAddress!, count: samples.count) }
        // Okno nejvýš tak dlouhé jako úsek (klasifikátor má spodní mez okna).
        let seconds = Double(samples.count) / sampleRate
        let constraint = request.windowDurationConstraint
        if case .durationRange(let range) = constraint {
            let wanted = min(max(1.0, range.start.seconds), seconds)
            guard wanted >= range.start.seconds else { return true }
            request.windowDuration = CMTime(seconds: wanted, preferredTimescale: 48_000)
        }
        let observer = Observer()
        let analyzer = SNAudioStreamAnalyzer(format: format)
        guard (try? analyzer.add(request, withObserver: observer)) != nil else { return true }
        analyzer.analyze(buffer, atAudioFramePosition: 0)
        analyzer.completeAnalysis()
        // Odmítne se jen úsek, kde jasně převládá něco jiného než řeč (hudba, hluk); tichou
        // nebo šeptanou řeč klasifikátor hodnotí nízko. Bez výsledku rozhodne model hlasu sám.
        return !observer.analyzed || observer.speech >= 0.25 || observer.other < 0.5
    }
}

// MARK: Zvuk

/// Zvuk úseků titulků jako 16 kHz mono. Úsek se vezme z mezipaměti mpv (`dump-cache` do dočasného
/// souboru) a dekóduje FFmpegem z MPVKit: žádné druhé spojení na zdroj (některé zdroje ho odmítnou)
/// a žádná data navíc. Úsek musí být v mezipaměti, tj. kousek dopředu nebo nedávno přehraný.
final class AudioSnippetReader: @unchecked Sendable {
    /// Zapíše úsek mezipaměti do souboru; vrací popis chyby, nebo nil.
    typealias Dump = @Sendable (_ start: Double, _ end: Double, _ path: String) -> String?

    private let dump: Dump
    private let queue = DispatchQueue(label: "fuze.audio-snippets", qos: .utility)

    static let sampleRate: Int32 = 16_000
    /// AVERROR_EOF a AVERROR(EAGAIN) jsou v C makra, Swift je nevidí.
    private static let errorEOF: Int32 = -0x2046_4F45
    private static let errorAgain: Int32 = -EAGAIN

    init(dump: @escaping Dump) {
        self.dump = dump
    }

    /// Vzorky úseku, nebo popis chyby.
    func samples(from start: Double, to end: Double) async -> (samples: [Float]?, error: String?) {
        await withCheckedContinuation { continuation in
            queue.async {
                let file = FileManager.default.temporaryDirectory.appending(path: "fuze-voice-\(UUID().uuidString).mkv")
                defer { try? FileManager.default.removeItem(at: file) }
                if let error = self.dump(start, end, file.path) {
                    continuation.resume(returning: (nil, "mezipaměť: \(error)"))
                    return
                }
                var result = Self.decode(file.path, seconds: end - start)
                if result.samples == nil {
                    // Úsek se do mezipaměti možná ještě nedostal; jeden další pokus.
                    Thread.sleep(forTimeInterval: 0.7)
                    if self.dump(start, end, file.path) == nil { result = Self.decode(file.path, seconds: end - start) }
                }
                continuation.resume(returning: result)
            }
        }
    }

    private static func message(_ step: String, _ code: Int32) -> String {
        var buffer = [CChar](repeating: 0, count: 256)
        av_strerror(code, &buffer, buffer.count)
        return "\(step): \(String(cString: buffer))"
    }

    /// Zvuk titulku z vypsaného úseku. Výpis začíná na klíčovém snímku videa před titulkem (i o několik
    /// sekund dřív), ale končí s ním, proto se bere konec dekódovaného zvuku v délce titulku.
    private static func decode(_ path: String, seconds: Double) -> (samples: [Float]?, error: String?) {
        var format: UnsafeMutablePointer<AVFormatContext>?
        let opened = avformat_open_input(&format, path, nil, nil)
        guard opened >= 0, let context = format else { return (nil, message("otevření úseku", opened)) }
        defer { avformat_close_input(&format) }
        let info = avformat_find_stream_info(context, nil)
        guard info >= 0 else { return (nil, message("čtení stop", info)) }
        var decoder: UnsafePointer<AVCodec>?
        let index = av_find_best_stream(context, AVMEDIA_TYPE_AUDIO, -1, -1, &decoder, 0)
        guard index >= 0, let decoder, let stream = context.pointee.streams[Int(index)] else {
            return (nil, message("zvuková stopa", index))
        }
        for i in 0..<Int(context.pointee.nb_streams) where Int32(i) != index {
            context.pointee.streams[i]?.pointee.discard = AVDISCARD_ALL
        }
        var codecContext = avcodec_alloc_context3(decoder)
        defer { avcodec_free_context(&codecContext) }
        guard let codec = codecContext else { return (nil, "dekodér") }
        let parameters = avcodec_parameters_to_context(codec, stream.pointee.codecpar)
        guard parameters >= 0 else { return (nil, message("parametry dekodéru", parameters)) }
        let codecOpened = avcodec_open2(codec, decoder, nil)
        guard codecOpened >= 0 else { return (nil, message("dekodér \(String(cString: decoder.pointee.name))", codecOpened)) }
        var mono = AVChannelLayout()
        av_channel_layout_default(&mono, 1)
        var resamplerContext: OpaquePointer?
        defer { swr_free(&resamplerContext) }
        guard swr_alloc_set_opts2(&resamplerContext, &mono, AV_SAMPLE_FMT_FLT, sampleRate,
                                  &codec.pointee.ch_layout, codec.pointee.sample_fmt, codec.pointee.sample_rate,
                                  0, nil) >= 0, let resampler = resamplerContext, swr_init(resampler) >= 0 else {
            return (nil, "převzorkování")
        }
        var packetPointer = av_packet_alloc()
        var framePointer = av_frame_alloc()
        defer {
            av_packet_free(&packetPointer)
            av_frame_free(&framePointer)
        }
        guard let packet = packetPointer, let frame = framePointer else { return (nil, "paměť") }
        var output: [Float] = []
        // Pojistka proti dlouhým úsekům (řídké klíčové snímky).
        let limit = Int(60 * Double(sampleRate))
        var readStatus: Int32 = 0
        reading: while true {
            readStatus = av_read_frame(context, packet)
            if readStatus < 0 { break }
            defer { av_packet_unref(packet) }
            guard packet.pointee.stream_index == index, avcodec_send_packet(codec, packet) >= 0 else { continue }
            while true {
                let status = avcodec_receive_frame(codec, frame)
                if status == errorAgain || status == errorEOF || status < 0 { break }
                defer { av_frame_unref(frame) }
                let capacity = swr_get_out_samples(resampler, frame.pointee.nb_samples)
                guard capacity > 0, let data = frame.pointee.extended_data else { continue }
                var buffer = [Float](repeating: 0, count: Int(capacity))
                let converted = buffer.withUnsafeMutableBytes { raw -> Int32 in
                    var out: UnsafeMutablePointer<UInt8>? = raw.baseAddress?.assumingMemoryBound(to: UInt8.self)
                    let input = UnsafeRawPointer(data).assumingMemoryBound(to: UnsafePointer<UInt8>?.self)
                    return swr_convert(resampler, &out, capacity, input, frame.pointee.nb_samples)
                }
                if converted > 0 { output += buffer.prefix(Int(converted)) }
                if output.count >= limit { break reading }
            }
        }
        guard !output.isEmpty else {
            if readStatus < 0, readStatus != errorEOF { return (nil, message("čtení úseku", readStatus)) }
            return (nil, "v úseku není zvuk")
        }
        return (Array(output.suffix(Int(seconds * Double(sampleRate)))), nil)
    }
}
