import AVFoundation
import CoreML
import Foundation
import Libavcodec
import Libavformat
import Libavutil
import Libswresample
import Observation
import SoundAnalysis

/// Rozpoznání, jestli titulek říká muž, nebo žena: zvuk úseku titulku (FFmpeg, 16 kHz mono)
/// a model JaesungHuh/voice-gender-classifier (ECAPA-TDNN, MIT) v Core ML.
/// Zvuk se čte druhým spojením ze stejného zdroje, jen úseky s titulky; u streamu to znamená
/// víc stažených dat, proto je to v Nastavení zvlášť a ve výchozím stavu vypnuté.
enum VoiceGenderSettings {
    static let key = "offlineVoiceGender"
    static var isEnabled: Bool { UserDefaults.standard.bool(forKey: key) }
}

// MARK: Model

@MainActor
@Observable
final class VoiceModelStore {
    static let shared = VoiceModelStore()
    static let url = URL(string: "https://github.com/AnrielK/Fuze/releases/download/voice-gender-v1/model.tar")!

    nonisolated static var directory: URL {
        OfflineModelStore.modelsDirectory.appending(path: "voice-gender", directoryHint: .isDirectory)
    }
    nonisolated static var modelURL: URL { directory.appending(path: "VoiceGender.mlmodelc") }
    nonisolated static var isInstalledOnDisk: Bool { FileManager.default.fileExists(atPath: modelURL.path) }

    private(set) var isInstalled = VoiceModelStore.isInstalledOnDisk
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
        } catch {
            self.error = error.localizedDescription
        }
    }

    func remove() async {
        await VoiceClassifier.shared.unload()
        try? FileManager.default.removeItem(at: Self.directory)
        isInstalled = false
    }
}

actor VoiceClassifier {
    static let shared = VoiceClassifier()
    private var model: MLModel?
    /// Proč poslední rozpoznání selhalo (diagnostika).
    private(set) var lastError: String?

    func unload() { model = nil }

    /// Rod a jistota (0,5–1) pro vzorky 16 kHz mono; nil, když model chybí nebo je úsek moc krátký.
    func classify(_ samples: [Float]) async -> (gender: Gender, confidence: Double)? {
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
                configuration.computeUnits = .all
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
            return female > male ? (.female, female) : (.male, male)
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

    init(url: URL, headers: [String: String]) {
        reader = AudioSnippetReader(url: url, headers: headers)
    }

    /// Výsledek rozpoznání jednoho úseku (i proč se nepovedlo; ukazuje ho diagnostika).
    struct Result: Sendable {
        enum Status: Sendable { case tooShort, noAudio(String), modelError(String), silence, noSpeech, uncertain, recognized }
        var status: Status
        var gender: Gender? = nil
        var confidence: Double? = nil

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
        let from = max(0, start)
        let to = min(end, from + 8)
        guard to - from >= 0.6 else { return Result(status: .tooShort) }
        let read = await reader.samples(from: from, to: to)
        guard let samples = read.samples else { return Result(status: .noAudio(read.error ?? "neznámá chyba")) }
        // Ticho nebo skoro ticho: nic k rozpoznání.
        let energy = samples.reduce(0) { $0 + $1 * $1 } / Float(max(samples.count, 1))
        guard energy > 1e-5 else { return Result(status: .silence) }
        // Hudbu a hluk by model hlasu s jistotou označil za muže; nejdřív se ověří, že jde o řeč.
        guard SpeechDetector.isSpeech(samples) else { return Result(status: .noSpeech) }
        guard let result = await VoiceClassifier.shared.classify(samples) else {
            return Result(status: .modelError(await VoiceClassifier.shared.lastError ?? "neznámá chyba"))
        }
        return Result(status: result.confidence >= Self.minimumConfidence ? .recognized : .uncertain,
                      gender: result.gender, confidence: result.confidence)
    }
}

/// Je v úseku řeč? Vestavěný klasifikátor zvuků v iOS (SoundAnalysis) rozezná řeč od hudby a hluku.
enum SpeechDetector {
    private final class Observer: NSObject, SNResultsObserving {
        var speech: Double = 0
        var analyzed = false
        func request(_ request: SNRequest, didProduce result: SNResult) {
            guard let result = result as? SNClassificationResult else { return }
            analyzed = true
            speech = max(speech, result.classification(forIdentifier: "speech")?.confidence ?? 0)
        }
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
        // Bez výsledku (moc krátký úsek) se rozhodne model hlasu sám.
        return !observer.analyzed || observer.speech >= 0.5
    }
}

// MARK: Zvuk

/// Dekóduje zvuk vybraných úseků zdroje do 16 kHz mono (FFmpeg z MPVKit).
final class AudioSnippetReader: @unchecked Sendable {
    private let url: URL
    private let headers: [String: String]
    private let queue = DispatchQueue(label: "fuze.audio-snippets", qos: .utility)
    private var format: UnsafeMutablePointer<AVFormatContext>?
    private var codec: UnsafeMutablePointer<AVCodecContext>?
    private var resampler: OpaquePointer?
    private var streamIndex: Int32 = -1
    private var failed = false
    private var openError: String?

    static let sampleRate: Int32 = 16_000
    /// AVERROR_EOF a AVERROR(EAGAIN) jsou v C makra, Swift je nevidí.
    private static let errorEOF: Int32 = -0x2046_4F45
    private static let errorAgain: Int32 = -EAGAIN

    init(url: URL, headers: [String: String]) {
        self.url = url
        self.headers = headers
    }

    deinit {
        avcodec_free_context(&codec)
        swr_free(&resampler)
        avformat_close_input(&format)
    }

    /// Vzorky úseku, nebo popis chyby (který krok FFmpeg selhal a proč).
    func samples(from start: Double, to end: Double) async -> (samples: [Float]?, error: String?) {
        await withCheckedContinuation { continuation in
            queue.async {
                self.lastError = nil
                let samples = self.read(from: start, to: end)
                continuation.resume(returning: (samples, samples == nil ? self.lastError ?? "žádný zvuk v úseku" : nil))
            }
        }
    }

    private var lastError: String?

    /// Zapamatuje chybu kroku i s textem chyby FFmpeg.
    @discardableResult
    private func fail(_ step: String, _ code: Int32? = nil) -> Bool {
        if let code {
            var buffer = [CChar](repeating: 0, count: 256)
            av_strerror(code, &buffer, buffer.count)
            lastError = "\(step): \(String(cString: buffer))"
        } else {
            lastError = step
        }
        return false
    }

    private func open() -> Bool {
        if resampler != nil { return true }
        // Otevření se nezkouší pořád dokola; chyba z prvního pokusu zůstane.
        if failed { return fail(openError ?? "otevření selhalo") }
        failed = true
        defer { if resampler == nil { openError = lastError } }
        var options: OpaquePointer?
        let headerText = headers.filter { !($0.key + $0.value).contains(where: \.isNewline) }
            .map { "\($0.key): \($0.value)\r\n" }.joined()
        if !headerText.isEmpty { av_dict_set(&options, "headers", headerText, 0) }
        // Stejný User-Agent jako mpv, ať server nerozlišuje druhé spojení (hlavička z addonu má přednost).
        if !headers.keys.contains(where: { $0.lowercased() == "user-agent" }) {
            av_dict_set(&options, "user_agent", "libmpv", 0)
        }
        av_dict_set(&options, "reconnect", "1", 0)
        av_dict_set(&options, "rw_timeout", "15000000", 0)
        defer { av_dict_free(&options) }
        var context: UnsafeMutablePointer<AVFormatContext>?
        let path = url.isFileURL ? url.path : url.absoluteString
        let opened = avformat_open_input(&context, path, nil, &options)
        guard opened >= 0, let context else { return fail("otevření", opened) }
        format = context
        let info = avformat_find_stream_info(context, nil)
        guard info >= 0 else { return fail("čtení stop", info) }
        var decoder: UnsafePointer<AVCodec>?
        let index = av_find_best_stream(context, AVMEDIA_TYPE_AUDIO, -1, -1, &decoder, 0)
        guard index >= 0, let decoder else { return fail("zvuková stopa", index) }
        streamIndex = index
        // Ostatní stopy se nedekódují (u prokládaného souboru se ale stejně čtou).
        for i in 0..<Int(context.pointee.nb_streams) where Int32(i) != index {
            context.pointee.streams[i]?.pointee.discard = AVDISCARD_ALL
        }
        guard let stream = context.pointee.streams[Int(index)], let codec = avcodec_alloc_context3(decoder) else {
            return fail("dekodér")
        }
        self.codec = codec
        let parameters = avcodec_parameters_to_context(codec, stream.pointee.codecpar)
        guard parameters >= 0 else { return fail("parametry dekodéru", parameters) }
        let codecOpened = avcodec_open2(codec, decoder, nil)
        guard codecOpened >= 0 else { return fail("dekodér \(String(cString: decoder.pointee.name))", codecOpened) }
        var mono = AVChannelLayout()
        av_channel_layout_default(&mono, 1)
        var swr: OpaquePointer?
        guard swr_alloc_set_opts2(&swr, &mono, AV_SAMPLE_FMT_FLT, Self.sampleRate,
                                  &codec.pointee.ch_layout, codec.pointee.sample_fmt, codec.pointee.sample_rate,
                                  0, nil) >= 0, let swr, swr_init(swr) >= 0 else { return fail("převzorkování") }
        resampler = swr
        failed = false
        return true
    }

    private func read(from start: Double, to end: Double) -> [Float]? {
        guard open(), let format, let codec, let resampler,
              let stream = format.pointee.streams[Int(streamIndex)] else { return nil }
        let timeBase = av_q2d(stream.pointee.time_base)
        guard timeBase > 0 else {
            fail("časová základna")
            return nil
        }
        let seek = av_seek_frame(format, streamIndex, Int64(start / timeBase), AVSEEK_FLAG_BACKWARD)
        guard seek >= 0 else {
            fail("přeskok na \(Int(start)) s", seek)
            return nil
        }
        avcodec_flush_buffers(codec)
        swr_init(resampler)
        var packetPointer = av_packet_alloc()
        var framePointer = av_frame_alloc()
        defer {
            av_packet_free(&packetPointer)
            av_frame_free(&framePointer)
        }
        guard let packet = packetPointer, let frame = framePointer else { return nil }
        var output: [Float] = []
        var firstTime: Double?
        let rate = Double(Self.sampleRate)
        var readStatus: Int32 = 0
        var packets = 0
        reading: while true {
            readStatus = av_read_frame(format, packet)
            if readStatus < 0 { break }
            packets += 1
            defer { av_packet_unref(packet) }
            guard packet.pointee.stream_index == streamIndex, avcodec_send_packet(codec, packet) >= 0 else { continue }
            while true {
                let status = avcodec_receive_frame(codec, frame)
                if status == Self.errorAgain || status == Self.errorEOF || status < 0 { break }
                defer { av_frame_unref(frame) }
                let pts = frame.pointee.best_effort_timestamp
                let time = pts == Int64.min ? (firstTime ?? start) : Double(pts) * timeBase
                let duration = Double(frame.pointee.nb_samples) / Double(max(frame.pointee.sample_rate, 1))
                if time + duration < start { continue }
                if time > end { break reading }
                if firstTime == nil { firstTime = time }
                let capacity = swr_get_out_samples(resampler, frame.pointee.nb_samples)
                guard capacity > 0, let data = frame.pointee.extended_data else { continue }
                var buffer = [Float](repeating: 0, count: Int(capacity))
                let converted = buffer.withUnsafeMutableBytes { raw -> Int32 in
                    var out: UnsafeMutablePointer<UInt8>? = raw.baseAddress?.assumingMemoryBound(to: UInt8.self)
                    let input = UnsafeRawPointer(data).assumingMemoryBound(to: UnsafePointer<UInt8>?.self)
                    return swr_convert(resampler, &out, capacity, input, frame.pointee.nb_samples)
                }
                if converted > 0 { output += buffer.prefix(Int(converted)) }
                if Double(output.count) / rate > end - start + 1 { break reading }
            }
        }
        guard let firstTime, !output.isEmpty else {
            if readStatus < 0, readStatus != Self.errorEOF {
                fail("čtení (\(packets) paketů)", readStatus)
            } else {
                fail("žádný zvuk v úseku (\(packets) paketů)")
            }
            return nil
        }
        // Oříznutí na úsek titulku (rámce začínají před ním).
        let skip = max(0, Int((start - firstTime) * rate))
        let length = Int((end - start) * rate)
        guard skip < output.count else { return nil }
        return Array(output[skip..<min(output.count, skip + length)])
    }
}
