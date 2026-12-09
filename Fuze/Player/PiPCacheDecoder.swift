import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import Libavcodec
import Libavformat
import Libavutil

/// Druhý zdroj obrazu pro okno PiP: komprimované video (H.264/HEVC/AV1) bere z vyrovnávací paměti
/// mpv (`dump-cache`, jako titulky ze snímků) a předává ho rovnou `AVSampleBufferDisplayLayer`.
/// Nic se znovu nestahuje a sami nic nedekódujeme: vrstva si video rozbalí hardwarově sama.
/// Časová osa vrstvy jede podle mpv, které dál hraje zvuk a drží data; jeho obraz se nekreslí.
final class PiPCacheDecoder: @unchecked Sendable {
    private let dump: AudioSnippetReader.Dump
    private let cacheEnd: () -> Double?
    private let probe: (Double) -> Double?
    /// Poloha zvuku přímo z mpv. Události času z mpv chodí jen při novém snímku videa a mpv
    /// během okna dekóduje jen klíčové snímky, takže by hodiny stály sekundy.
    private let clock: () -> Double?
    private let layer: AVSampleBufferDisplayLayer
    private let timebase: CMTimebase?
    private let queue = DispatchQueue(label: "fuze.pip-cache-feed", qos: .userInitiated)
    private let lock = NSLock()

    // Stav hodin (z hlavního vlákna).
    private var clockTime = 0.0
    private var clockPaused = false
    private var clockSpeed = 1.0

    // Stav podávání (jen na `queue`).
    private var running = false
    private var generation = 0
    private var format: CMVideoFormatDescription?
    private var formatKey: Data?
    private var readUntil = 0.0
    /// Časy (ms) snímků už poslaných do vrstvy: úseky výpisu se překrývají.
    private var sent = Set<Int64>()
    /// Otisk paketu → jeho skutečný čas. Výpis má časy od nuly (od klíčového snímku), takže se další
    /// úseky srovnávají podle paketů, které už vrstva dostala, ne odhadem z konce úseku.
    private var known: [UInt64: Double] = [:]
    private var needKeyframe = true
    private var showFrom = 0.0
    private var expectedTime = 0.0
    private var flushPending = false

    // Diagnostika (pod zámkem).
    private var frames = 0
    private var codecName = "?"
    private var problem: String?
    private var lastPTS = 0.0
    private var lastOffset = 0.0
    private var chunks = 0
    private var dumpMillis = 0.0
    private var parseMillis = 0.0
    private var lastNew = 0
    private var lastRange = ""
    private var stock = 0.0
    private var ahead = 0.0

    /// Kolik videa (s) se drží ve vrstvě dopředu a pod kolik se doplňuje. Výpis z mezipaměti
    /// začíná vždy klíčovým snímkem, proto se dělá zřídka a po větších kusech.
    private static let lead = 6.0
    private static let refillBelow = 3.0
    /// Nejvyšší čas snímku poslaného do vrstvy.
    private var fedUntil = -Double.infinity
    /// Skutečné časy posledních poslaných klíčových snímků. mpv vypisuje jen od klíčového snímku
    /// uvnitř poslední *celé* skupiny snímků (`seek_end`), proto se další výpis začíná u nich.
    private var keys: [Double] = []
    /// Poslední výpis měl data.
    private var chunkOK = false
    private var codecID = AV_CODEC_ID_NONE
    private var lastDTS = -Double.infinity
    private var resyncs = 0

    init(dump: @escaping AudioSnippetReader.Dump, cacheEnd: @escaping () -> Double?,
         probe: @escaping (Double) -> Double?,
         clock: @escaping () -> Double?,
         layer: AVSampleBufferDisplayLayer, timebase: CMTimebase?) {
        self.dump = dump
        self.cacheEnd = cacheEnd
        self.probe = probe
        self.clock = clock
        self.layer = layer
        self.timebase = timebase
    }

    /// Počet snímků poslaných do vrstvy od posledního startu.
    var frameCount: Int { lock.withLock { frames } }

    /// Snímek, který vrstva právě ukazuje (kryt při návratu do aplikace).
    var lastFrame: CVPixelBuffer? { layer.sampleBufferRenderer.displayedPixelBuffer() }

    /// Stav pro diagnostiku.
    var status: String {
        let renderer = layer.sampleBufferRenderer
        let clock = timebase.map { CMTimebaseGetTime($0).seconds } ?? .nan
        let failed = renderer.status == .failed ? (renderer.error?.localizedDescription ?? "chyba") : nil
        let flush = renderer.requiresFlushToResumeDecoding
        let shown = renderer.displayedPixelBuffer() != nil
        return lock.withLock {
            var text = "\(codecName), snímků \(frames), obraz \(shown ? "ano" : "ne"), čas \(String(format: "%.1f", clock)) / \(String(format: "%.1f", lastPTS))"
            if let failed { text += ", vrstva: \(failed)" }
            if flush { text += ", čeká na flush" }
            if lastOffset != 0 { text += ", posun \(String(format: "%.2f", lastOffset))" }
            text += "\nsrovnání hodin \(resyncs), kusů \(chunks), výpis \(Int(dumpMillis)) ms, čtení \(Int(parseMillis)) ms, nových \(lastNew), "
                + "zásoba \(String(format: "%.1f", stock)) s, paměť +\(String(format: "%.1f", ahead)) s, úsek \(lastRange)"
            if let problem { text += ", \(problem)" }
            return text
        }
    }

    /// Čas, pauza a rychlost přehrávače (volá se z hlavního vlákna při změnách).
    func update(time: Double, paused: Bool, speed: Double) {
        lock.withLock {
            clockTime = time
            clockPaused = paused
            clockSpeed = speed
        }
        syncTimebase(time: time, paused: paused, speed: speed, force: false)
    }

    private func syncTimebase(time: Double, paused: Bool, speed: Double, force: Bool) {
        guard let timebase else { return }
        let current = CMTimebaseGetTime(timebase).seconds
        // Drobné rozdíly hodin mpv se nedorovnávají: každé posunutí času vrstvy = zaškobrtnutí obrazu.
        if force || !current.isFinite || abs(current - time) > 0.5 {
            CMTimebaseSetTime(timebase, time: CMTime(seconds: time, preferredTimescale: 90_000))
            if !force { lock.withLock { resyncs += 1 } }
        }
        CMTimebaseSetRate(timebase, rate: paused ? 0 : speed)
    }

    /// Spustí podávání od daného času (klíčový snímek se hledá pár sekund zpátky).
    func start(at time: Double) {
        queue.async { [self] in
            running = true
            generation += 1
            lock.withLock {
                frames = 0
                resyncs = 0
                problem = nil
            }
            let (t, paused, speed) = lock.withLock { (clockTime, clockPaused, clockSpeed) }
            syncTimebase(time: t, paused: paused, speed: speed, force: true)
            // Vrstva se maže až s prvním vlastním snímkem: do té doby zůstane připravený snímek.
            reset(at: time, flush: false)
            tick(generation)
        }
    }

    func stop() {
        queue.async { [self] in
            running = false
            generation += 1
            pending.removeAll()
            if requesting {
                layer.sampleBufferRenderer.stopRequestingMediaData()
                requesting = false
            }
        }
    }

    /// Po skoku v čase (přetočení) se podává znovu od nového místa.
    private func reset(at time: Double, flush: Bool = true) {
        if flush {
            layer.sampleBufferRenderer.flush()
            pending.removeAll()
        } else { flushPending = true }
        needKeyframe = true
        sent.removeAll()
        known.removeAll()
        lastDTS = -.infinity
        fedUntil = -.infinity
        keys.removeAll()
        // mpv začne výpis sám u klíčového snímku před tímto časem.
        readUntil = max(time, 0)
        showFrom = time - 0.05
        expectedTime = time
    }

    private func tick(_ token: Int) {
        guard running, token == generation else { return }
        var (now, paused, speed) = lock.withLock { (clockTime, clockPaused, clockSpeed) }
        if !paused, let audio = clock(), audio.isFinite {
            now = audio
            lock.withLock { clockTime = audio }
            syncTimebase(time: audio, paused: paused, speed: speed, force: false)
        }
        let available0 = cacheEnd()
        lock.withLock {
            stock = fedUntil.isFinite ? fedUntil - now : 0
            ahead = (available0 ?? now) - now
        }
        // Skok v čase (přetočení v okně nebo v aplikaci).
        if abs(now - expectedTime) > 3 {
            reset(at: now)
            syncTimebase(time: now, paused: paused, speed: speed, force: true)
        }
        expectedTime = now
        // Systém vrstvě dekodér zrušil (třeba při odchodu na plochu): znovu od klíčového snímku.
        if layer.sampleBufferRenderer.requiresFlushToResumeDecoding {
            note("dekodér vrstvy obnoven")
            reset(at: now)
        }
        if let available = cacheEnd() {
            if needKeyframe || fedUntil - now < Self.refillBelow {
                // První kus krátký (rychlý první snímek), další do zásoby.
                let end = min(now + (needKeyframe ? 1.5 : Self.lead), available - 0.1)
                if end > max(fedUntil, readUntil) + 0.3 || needKeyframe {
                    // Začátky k vyzkoušení: od posledních klíčových snímků (překryv = přesné navázání),
                    // na začátku od aktuálního času a o kus dřív (dlouhé skupiny snímků).
                    let starts: [(Double, Double?)] = keys.isEmpty
                        ? [(readUntil, nil), (readUntil - 5, nil), (readUntil - 12, nil), (readUntil - 25, nil)]
                        : keys.suffix(3).reversed().map { ($0 + 0.001, $0) }
                    for (start, key) in starts where start >= 0 {
                        chunkOK = false
                        feedChunk(from: start, to: max(end, start + 0.5), key: key)
                        if chunkOK { break }
                    }
                }
            }
        } else {
            note("mezipaměť nedostupná")
        }
        let delay = paused ? 0.5 : 0.3
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in self?.tick(token) }
    }

    private func note(_ text: String) { lock.withLock { problem = text } }

    // MARK: Úsek mezipaměti

    /// `key`: skutečný čas klíčového snímku, kterým výpis začíná (když ho známe).
    private func feedChunk(from start: Double, to end: Double, key keyStart: Double? = nil) {
        let file = FileManager.default.temporaryDirectory.appending(path: "fuze-pip-\(UUID().uuidString).mkv")
        defer { try? FileManager.default.removeItem(at: file) }
        let began = Date.now
        if let error = dump(start, end, file.path) { return note("výpis: \(error)") }
        let dumped = Date.now
        defer {
            let finished = Date.now
            lock.withLock {
                chunks += 1
                dumpMillis = dumped.timeIntervalSince(began) * 1000
                parseMillis = finished.timeIntervalSince(dumped) * 1000
                lastRange = String(format: "%.1f–%.1f", start, end)
            }
        }
        var newFrames = 0
        defer { lock.withLock { lastNew = newFrames } }

        var context: UnsafeMutablePointer<AVFormatContext>?
        guard avformat_open_input(&context, file.path, nil, nil) >= 0, let format = context else {
            return note("výpis nejde otevřít")
        }
        defer { avformat_close_input(&context) }
        // `avformat_find_stream_info` vynechán: zkušebně dekóduje snímky (4K HEVC v procesoru);
        // MKV má parametry kodeku přímo v hlavičce.
        let index = av_find_best_stream(format, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0)
        guard index >= 0, let stream = format.pointee.streams[Int(index)], let parameters = stream.pointee.codecpar else {
            return note("ve výpisu není video")
        }
        for i in 0..<Int(format.pointee.nb_streams) where Int32(i) != index {
            format.pointee.streams[i]?.pointee.discard = AVDISCARD_ALL
        }
        guard let description = formatDescription(parameters) else { return }
        let base = stream.pointee.time_base

        // Pakety přečíst celé, posun časů výpisu se dopočítá z konce úseku (jako u titulků).
        var packets: [UnsafeMutablePointer<AVPacket>] = []
        defer {
            for packet in packets {
                var pointer: UnsafeMutablePointer<AVPacket>? = packet
                av_packet_free(&pointer)
            }
        }
        guard let reading = av_packet_alloc() else { return }
        var readingPointer: UnsafeMutablePointer<AVPacket>? = reading
        defer { av_packet_free(&readingPointer) }
        var lastEnd = -Double.infinity
        var firstStart = Double.infinity
        while av_read_frame(format, reading) >= 0 {
            defer { av_packet_unref(reading) }
            guard reading.pointee.stream_index == index, let copy = av_packet_clone(reading) else { continue }
            packets.append(copy)
            let pts = copy.pointee.pts != Int64.min ? copy.pointee.pts : copy.pointee.dts
            if pts != Int64.min {
                lastEnd = max(lastEnd, Self.seconds(pts + max(copy.pointee.duration, 0), base))
                firstStart = min(firstStart, Self.seconds(pts, base))
            }
        }
        guard !packets.isEmpty else { return note("prázdný výpis") }
        chunkOK = true
        lock.withLock { problem = nil }
        // Výpis začíná klíčovým snímkem před `start` a končí, kde mají data konec (ne přesně v `end`).
        // Časy ve výpisu jsou obvykle původní: pak se nic neposouvá. Jen když zjevně začínají jinde
        // (od nuly), dopočítá se posun z konce úseku. Dřív se posun počítal pokaždé z konce a kus
        // končící klíčovým snímkem posunul obraz o celou skupinu snímků → zásek, skok, zásek.
        var offset = 0.0
        var anchored = false
        // Výpis začíná klíčovým snímkem, který už vrstva má a jehož čas známe: přesné navázání.
        // (Otisky paketů jsou až záloha: ve statických scénách bývají pakety stejné a otisk by
        // ukázal na jiný snímek → poslané znovu → rozbitý obraz.)
        if let keyStart,
           let firstKey = packets.first(where: { $0.pointee.flags & AV_PKT_FLAG_KEY != 0 }) {
            let raw = firstKey.pointee.pts != Int64.min ? firstKey.pointee.pts : firstKey.pointee.dts
            if raw != Int64.min {
                offset = keyStart - Self.seconds(raw, base)
                anchored = true
            }
        }
        if !anchored && !known.isEmpty {
            for packet in packets {
                let raw = packet.pointee.pts != Int64.min ? packet.pointee.pts : packet.pointee.dts
                guard raw != Int64.min, let absolute = known[Self.fingerprint(packet)] else { continue }
                offset = absolute - Self.seconds(raw, base)
                anchored = true
                break
            }
        }
        if !anchored {
            if !known.isEmpty { note("úsek nenavazuje") }
            if let keyStart = probe(start) {
                // Přesně: mpv řekne čas začátku skupiny snímků, od které výpis začíná
                // (nejmenší čas zobrazení v ní); ve výpisu je to nejmenší čas té skupiny.
                var groupMin = Double.infinity
                var seenKey = false
                for packet in packets {
                    let isKey = packet.pointee.flags & AV_PKT_FLAG_KEY != 0
                    if isKey && seenKey { break }
                    if isKey { seenKey = true }
                    guard seenKey else { continue }
                    let raw = packet.pointee.pts != Int64.min ? packet.pointee.pts : packet.pointee.dts
                    if raw != Int64.min { groupMin = min(groupMin, Self.seconds(raw, base)) }
                }
                if groupMin.isFinite { offset = keyStart - groupMin }
            } else if firstStart >= start - 30 && firstStart <= start + 1 {
                offset = 0   // původní časy
            } else if lastEnd.isFinite {
                offset = end - lastEnd   // nouzový odhad
                note("posun odhadem")
            }
        }
        lock.withLock { lastOffset = offset }

        // Po startu/přetočení až od posledního klíčového snímku před cílem. Ukazovat se začne kousek
        // před aktuálním časem: snímky od klíčového se mezitím rozbalí a první obraz nepřijde pozdě.
        var first = 0
        if needKeyframe {
            let clock = lock.withLock { clockTime }
            showFrom = max(showFrom, clock + 0.35)
            var found = false
            // Začít jde jen od opravdového bodu vstupu (H.264 IDR, HEVC IRAP). MKV označí jako
            // klíčový i obyčejný I-snímek; od něj by H.264 skládal obraz z chybějících předloh → kostičky.
            for (i, packet) in packets.enumerated() where isSync(packet) {
                let raw = packet.pointee.pts != Int64.min ? packet.pointee.pts : packet.pointee.dts
                guard raw != Int64.min else { continue }
                if !found || Self.seconds(raw, base) + offset <= showFrom + 0.05 {
                    first = i
                    found = true
                } else { break }
            }
            guard found else {
                chunkOK = false
                return note("bez IDR snímku")
            }
        }

        // Pakety jdou v pořadí souboru (= pořadí dekódování). MKV nemá DTS a časy snímků s B-snímky
        // nejdou popořadě, proto se překryv hlídá podle času zobrazení, ne podle „posledního času“.
        var selected: [(packet: UnsafeMutablePointer<AVPacket>, pts: Double, duration: Double, key: Bool)] = []
        for packet in packets[first...] {
            let raw = packet.pointee.pts != Int64.min ? packet.pointee.pts : packet.pointee.dts
            guard raw != Int64.min else { continue }
            let pts = Self.seconds(raw, base) + offset
            let millis = Int64((pts * 1000).rounded())
            guard !sent.contains(millis) else { continue }
            let key = packet.pointee.flags & AV_PKT_FLAG_KEY != 0
            let sync = key && isSync(packet)
            if needKeyframe {
                guard sync else { continue }
                needKeyframe = false
            }
            sent.insert(millis)
            if key {
                keys.append(pts)
                if keys.count > 4 { keys.removeFirst() }
            }
            newFrames += 1
            known[Self.fingerprint(packet)] = pts
            fedUntil = max(fedUntil, pts)
            let duration = packet.pointee.duration > 0 ? Self.seconds(packet.pointee.duration, base) : 0
            selected.append((packet, pts, duration, sync))
        }
        // MKV nemá časy dekódování; vrstva je u B-snímků potřebuje. Pakety jsou v pořadí dekódování,
        // takže i-tý čas dekódování = i-tý nejmenší čas zobrazení minus zpoždění přeuspořádání.
        let sortedPTS = selected.map(\.pts).sorted()
        var delay = 0.0
        for (i, item) in selected.enumerated() { delay = max(delay, sortedPTS[i] - item.pts) }
        for (i, item) in selected.enumerated() {
            var dts = sortedPTS[i] - delay
            if dts <= lastDTS { dts = lastDTS + 0.0001 }
            dts = min(dts, item.pts)
            lastDTS = dts
            enqueue(item.packet, format: description, pts: item.pts, dts: dts, duration: item.duration, key: item.key)
        }
        // Staré časy pryč, ať množina neroste.
        if sent.count > 3000 {
            let limit = Int64((showFrom - 30) * 1000)
            sent = sent.filter { $0 > limit }
            known = known.filter { $0.value * 1000 > Double(limit) }
        }
    }

    /// Otisk paketu (velikost + FNV-1a ze začátku a konce dat).
    private static func fingerprint(_ packet: UnsafeMutablePointer<AVPacket>) -> UInt64 {
        let size = Int(packet.pointee.size)
        var hash: UInt64 = 0xcbf29ce484222325 ^ UInt64(size)
        guard let data = packet.pointee.data, size > 0 else { return hash }
        func mix(_ range: Range<Int>) {
            for i in range {
                hash ^= UInt64(data[i])
                hash = hash &* 0x100000001b3
            }
        }
        mix(0..<min(size, 64))
        if size > 64 { mix(max(64, size - 64)..<size) }
        return hash
    }

    private static func seconds(_ value: Int64, _ base: AVRational) -> Double {
        Double(value) * Double(base.num) / Double(max(base.den, 1))
    }

    // MARK: Popis formátu

    /// Popis komprimovaného videa pro vrstvu z `extradata` kontejneru (avcC/hvcC/av1C).
    private func formatDescription(_ parameters: UnsafeMutablePointer<AVCodecParameters>) -> CMVideoFormatDescription? {
        let p = parameters.pointee
        let codec: CMVideoCodecType
        let atom: String
        let name: String
        switch p.codec_id {
        case AV_CODEC_ID_H264: codec = kCMVideoCodecType_H264; atom = "avcC"; name = "H.264"
        case AV_CODEC_ID_HEVC: codec = kCMVideoCodecType_HEVC; atom = "hvcC"; name = "HEVC"
        case AV_CODEC_ID_AV1: codec = kCMVideoCodecType_AV1; atom = "av1C"; name = "AV1"
        default:
            let other = String(cString: avcodec_get_name(p.codec_id))
            lock.withLock { codecName = other }
            note("kodek nejde předat")
            return nil
        }
        lock.withLock { codecName = name }
        codecID = p.codec_id
        guard let extradata = p.extradata, p.extradata_size > 0 else {
            note("chybí parametry kodeku")
            return nil
        }
        let data = Data(bytes: extradata, count: Int(p.extradata_size))
        // Parametry Annex B (začínají 00 00 01) vrstva neumí; MKV/MP4 mají formát s délkami.
        if codec != kCMVideoCodecType_AV1, data.starts(with: [0, 0, 1]) || data.starts(with: [0, 0, 0, 1]) {
            note("parametry ve formátu Annex B")
            return nil
        }
        if let format, formatKey == data { return format }
        var extensions: [CFString: Any] = [
            kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms: [atom: data],
        ]
        // Barvy (HDR10/HLG), ať vrstva obraz správně namapuje.
        if p.color_primaries == AVCOL_PRI_BT2020 {
            extensions[kCMFormatDescriptionExtension_ColorPrimaries] = kCMFormatDescriptionColorPrimaries_ITU_R_2020
            extensions[kCMFormatDescriptionExtension_YCbCrMatrix] = kCMFormatDescriptionYCbCrMatrix_ITU_R_2020
        }
        if p.color_trc == AVCOL_TRC_SMPTE2084 {
            extensions[kCMFormatDescriptionExtension_TransferFunction] = kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ
        } else if p.color_trc == AVCOL_TRC_ARIB_STD_B67 {
            extensions[kCMFormatDescriptionExtension_TransferFunction] = kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG
        }
        var created: CMVideoFormatDescription?
        let status = CMVideoFormatDescriptionCreate(allocator: nil, codecType: codec,
                                                    width: p.width, height: p.height,
                                                    extensions: extensions as CFDictionary,
                                                    formatDescriptionOut: &created)
        guard status == noErr, let created else {
            note("popis formátu \(status)")
            return nil
        }
        format = created
        formatKey = data
        return created
    }

    // MARK: Vrstva

    private func enqueue(_ packet: UnsafeMutablePointer<AVPacket>, format: CMVideoFormatDescription,
                         pts: Double, dts: Double, duration: Double, key: Bool) {
        let size = Int(packet.pointee.size)
        guard size > 0, let source = packet.pointee.data else { return }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: size,
                                                 blockAllocator: nil, customBlockSource: nil, offsetToData: 0,
                                                 dataLength: size, flags: kCMBlockBufferAssureMemoryNowFlag,
                                                 blockBufferOut: &block) == noErr, let block,
              CMBlockBufferReplaceDataBytes(with: source, blockBuffer: block, offsetIntoDestination: 0,
                                            dataLength: size) == noErr else { return }
        var timing = CMSampleTimingInfo(
            duration: duration > 0 ? CMTime(seconds: duration, preferredTimescale: 90_000) : .invalid,
            presentationTimeStamp: CMTime(seconds: pts, preferredTimescale: 90_000),
            // Dopočítané časy dekódování obraz zhoršily; vrstva si pořadí srovná sama.
            decodeTimeStamp: .invalid)
        var sampleSize = size
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format,
                                        sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                        sampleSizeEntryCount: 1, sampleSizeArray: &sampleSize,
                                        sampleBufferOut: &sample) == noErr, let sample else { return }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dictionary = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            if !key {
                CFDictionarySetValue(dictionary, Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                                     Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            }
            // Snímky před cílem (od klíčového snímku) se jen rozbalí, neukazují se.
            if pts < showFrom {
                CFDictionarySetValue(dictionary, Unmanaged.passUnretained(kCMSampleAttachmentKey_DoNotDisplay).toOpaque(),
                                     Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            }
        }
        let renderer = layer.sampleBufferRenderer
        if flushPending {
            // Připravený snímek nahradí vlastní obraz.
            renderer.flush()
            pending.removeAll()
            flushPending = false
        }
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
            note(renderer.status == .failed ? "vrstva: \(renderer.error?.localizedDescription ?? "chyba")" : "vrstva chce znovu začít")
            renderer.flush()
            pending.removeAll()
            needKeyframe = true
            sent.removeAll()
            known.removeAll()
            lastDTS = -.infinity
            return
        }
        // Do vrstvy jen tolik, kolik chce (`isReadyForMoreMediaData`); zbytek čeká. Vrstva jinak
        // rozbalí celou zásobu dopředu (u 4K stovky MB snímků) a obraz pak sekal.
        pending.append(sample)
        lock.withLock { lastPTS = pts }
        drain()
    }

    private var pending: [CMSampleBuffer] = []
    private var requesting = false

    /// Pošle čekající snímky, kolik vrstva zrovna vezme (jen na `queue`).
    private func drain() {
        let renderer = layer.sampleBufferRenderer
        if !requesting {
            requesting = true
            renderer.requestMediaDataWhenReady(on: queue) { [weak self] in self?.drain() }
        }
        var count = 0
        while renderer.isReadyForMoreMediaData, !pending.isEmpty {
            renderer.enqueue(pending.removeFirst())
            count += 1
        }
        if count > 0 { lock.withLock { frames += count } }
    }

    /// Otevřený bod vstupu: H.264 IDR (NAL 5), HEVC IRAP (NAL 16–21); jiné kodeky podle značky.
    private func isSync(_ packet: UnsafeMutablePointer<AVPacket>) -> Bool {
        guard packet.pointee.flags & AV_PKT_FLAG_KEY != 0 else { return false }
        guard codecID == AV_CODEC_ID_H264 || codecID == AV_CODEC_ID_HEVC,
              let data = packet.pointee.data else { return true }
        let size = Int(packet.pointee.size)
        var offset = 0
        while offset + 5 <= size {
            let length = Int(data[offset]) << 24 | Int(data[offset + 1]) << 16 | Int(data[offset + 2]) << 8 | Int(data[offset + 3])
            let header = data[offset + 4]
            if codecID == AV_CODEC_ID_H264 {
                if header & 0x1f == 5 { return true }
            } else {
                let type = (header >> 1) & 0x3f
                if (16...21).contains(type) { return true }
            }
            guard length > 0 else { break }
            offset += 4 + length
        }
        return false
    }
}
