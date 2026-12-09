import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import Libavcodec
import Libavformat
import Libavutil
import VideoToolbox

/// Druhý dekodér pro obraz v obraze: video bere z vyrovnávací paměti mpv (`dump-cache`, jako
/// titulky ze snímků), takže se nic nestahuje znovu. Dekóduje hardwarově (VideoToolbox přes
/// libavcodec), snímky zmenší na velikost okna a posílá je s časem do `AVSampleBufferDisplayLayer`.
/// Časová osa vrstvy jede podle mpv, které dál hraje zvuk a drží data; jeho obraz se zatím nekreslí.
final class PiPCacheDecoder: @unchecked Sendable {
    private let dump: AudioSnippetReader.Dump
    private let cacheEnd: () -> Double?
    private let layer: AVSampleBufferDisplayLayer
    private let timebase: CMTimebase?
    private let queue = DispatchQueue(label: "fuze.pip-cache-decoder", qos: .userInitiated)
    private let lock = NSLock()

    // Stav hodin (z hlavního vlákna).
    private var clockTime = 0.0
    private var clockPaused = false
    private var clockSpeed = 1.0

    // Stav dekodéru (jen na `queue`).
    private var running = false
    private var generation = 0
    private var codec: UnsafeMutablePointer<AVCodecContext>?
    private var device: UnsafeMutablePointer<AVBufferRef>?
    private var codecID = AV_CODEC_ID_NONE
    private var readUntil = 0.0
    private var lastDTS = -Double.infinity
    private var needKeyframe = true
    private var discardBefore = 0.0
    private var expectedTime = 0.0
    private var transfer: VTPixelTransferSession?
    private var pool: CVPixelBufferPool?
    private var poolKey = (width: 0, height: 0, format: OSType(0))
    private var frames = 0
    private var last: CVPixelBuffer?

    /// Jak daleko dopředu se dekóduje (s). Víc snímků = víc paměti.
    private static let lead = 1.6
    /// Šířka snímků pro okno PiP.
    private static let width = 960

    init(dump: @escaping AudioSnippetReader.Dump, cacheEnd: @escaping () -> Double?,
         layer: AVSampleBufferDisplayLayer, timebase: CMTimebase?) {
        self.dump = dump
        self.cacheEnd = cacheEnd
        self.layer = layer
        self.timebase = timebase
    }

    deinit {
        if codec != nil { avcodec_free_context(&codec) }
        if device != nil { av_buffer_unref(&device) }
    }

    /// Počet snímků poslaných do vrstvy od posledního startu.
    var frameCount: Int { lock.withLock { frames } }

    /// Poslední snímek (pro kryt při návratu do aplikace).
    var lastFrame: CVPixelBuffer? { lock.withLock { last } }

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
        if force || !current.isFinite || abs(current - time) > 0.15 {
            CMTimebaseSetTime(timebase, time: CMTime(seconds: time, preferredTimescale: 90_000))
        }
        CMTimebaseSetRate(timebase, rate: paused ? 0 : speed)
    }

    /// Spustí dekódování od daného času (klíčový snímek se hledá pár sekund zpátky).
    func start(at time: Double) {
        queue.async { [self] in
            running = true
            generation += 1
            // Vrstva se nemaže: připravený snímek zůstane vidět, než přijde první dekódovaný.
            reset(at: time, flush: false)
            lock.withLock { frames = 0 }
            let (t, paused, speed) = lock.withLock { (clockTime, clockPaused, clockSpeed) }
            syncTimebase(time: t, paused: paused, speed: speed, force: true)
            tick(generation)
        }
    }

    func stop() {
        queue.async { [self] in
            running = false
            generation += 1
        }
    }

    /// Po skoku v čase (přetočení) se dekóduje znovu od nového místa.
    private func reset(at time: Double, flush: Bool = true) {
        if let codec { avcodec_flush_buffers(codec) }
        if flush { layer.sampleBufferRenderer.flush() }
        needKeyframe = true
        lastDTS = -.infinity
        readUntil = max(time - 7, 0)
        discardBefore = time - 0.05
        expectedTime = time
    }

    private func tick(_ token: Int) {
        guard running, token == generation else { return }
        let (now, paused) = lock.withLock { (clockTime, clockPaused) }
        // Skok v čase (přetočení v okně nebo v aplikaci).
        if abs(now - expectedTime) > 3 {
            reset(at: now)
        }
        expectedTime = now
        let target = now + Self.lead
        if readUntil < target, let available = cacheEnd() {
            // Po startu jen kousek za aktuální pozici, ať je první snímek co nejdřív.
            let end = min(needKeyframe ? now + 0.6 : target + 1, available - 0.1)
            if end > readUntil + 0.15 {
                decodeChunk(from: readUntil, to: end)
                readUntil = end
            }
        }
        let delay = paused ? 0.5 : 0.25
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in self?.tick(token) }
    }

    // MARK: Úsek mezipaměti

    private func decodeChunk(from start: Double, to end: Double) {
        let file = FileManager.default.temporaryDirectory.appending(path: "fuze-pip-\(UUID().uuidString).mkv")
        defer { try? FileManager.default.removeItem(at: file) }
        guard dump(start, end, file.path) == nil else { return }

        var format: UnsafeMutablePointer<AVFormatContext>?
        guard avformat_open_input(&format, file.path, nil, nil) >= 0, let context = format else { return }
        defer { avformat_close_input(&format) }
        guard avformat_find_stream_info(context, nil) >= 0 else { return }
        let index = av_find_best_stream(context, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0)
        guard index >= 0, let stream = context.pointee.streams[Int(index)], let parameters = stream.pointee.codecpar else { return }
        for i in 0..<Int(context.pointee.nb_streams) where Int32(i) != index {
            context.pointee.streams[i]?.pointee.discard = AVDISCARD_ALL
        }
        guard prepareCodec(parameters) else { return }
        let base = stream.pointee.time_base

        // Pakety přečíst celé, posun časů výpisu se dopočítá z konce úseku (jako u titulků).
        var packets: [UnsafeMutablePointer<AVPacket>] = []
        defer {
            for packet in packets {
                var pointer: UnsafeMutablePointer<AVPacket>? = packet
                av_packet_free(&pointer)
            }
        }
        var lastEnd = -Double.infinity
        guard let reading = av_packet_alloc() else { return }
        var readingPointer: UnsafeMutablePointer<AVPacket>? = reading
        defer { av_packet_free(&readingPointer) }
        while av_read_frame(context, reading) >= 0 {
            defer { av_packet_unref(reading) }
            guard reading.pointee.stream_index == index, let copy = av_packet_clone(reading) else { continue }
            packets.append(copy)
            let pts = copy.pointee.pts != Int64.min ? copy.pointee.pts : copy.pointee.dts
            if pts != Int64.min {
                lastEnd = max(lastEnd, Self.seconds(pts + max(copy.pointee.duration, 0), base))
            }
        }
        var offset = lastEnd.isFinite ? end - lastEnd : 0
        if abs(offset) < 1.5 { offset = 0 }

        // Po startu/přetočení se dekóduje až od posledního klíčového snímku před cílem,
        // ne od začátku úseku (u 4K to jsou sekundy práce navíc).
        var first = 0
        if needKeyframe {
            for (i, packet) in packets.enumerated() where packet.pointee.flags & AV_PKT_FLAG_KEY != 0 {
                let raw = packet.pointee.pts != Int64.min ? packet.pointee.pts : packet.pointee.dts
                guard raw != Int64.min else { continue }
                if Self.seconds(raw, base) + offset <= discardBefore + 0.05 { first = i } else { break }
            }
        }

        for packet in packets[first...] {
            let rawDTS = packet.pointee.dts != Int64.min ? packet.pointee.dts : packet.pointee.pts
            let rawPTS = packet.pointee.pts != Int64.min ? packet.pointee.pts : rawDTS
            guard rawDTS != Int64.min else { continue }
            let dts = Self.seconds(rawDTS, base) + offset
            let pts = Self.seconds(rawPTS, base) + offset
            // Překryv úseků: pakety už poslané se přeskočí.
            guard dts > lastDTS + 0.0005 else { continue }
            if needKeyframe {
                guard packet.pointee.flags & AV_PKT_FLAG_KEY != 0 else { continue }
                needKeyframe = false
            }
            lastDTS = dts
            packet.pointee.dts = Int64(dts * 1_000_000)
            packet.pointee.pts = Int64(pts * 1_000_000)
            packet.pointee.duration = 0
            send(packet)
        }
    }

    private static func seconds(_ value: Int64, _ base: AVRational) -> Double {
        Double(value) * Double(base.num) / Double(max(base.den, 1))
    }

    // MARK: Dekodér

    private func prepareCodec(_ parameters: UnsafeMutablePointer<AVCodecParameters>) -> Bool {
        if codec != nil, codecID == parameters.pointee.codec_id { return true }
        if codec != nil { avcodec_free_context(&codec) }
        guard let decoder = avcodec_find_decoder(parameters.pointee.codec_id),
              let created = avcodec_alloc_context3(decoder) else { return false }
        codec = created
        codecID = parameters.pointee.codec_id
        guard avcodec_parameters_to_context(created, parameters) >= 0 else { return false }
        created.pointee.pkt_timebase = AVRational(num: 1, den: 1_000_000)
        if device == nil {
            av_hwdevice_ctx_create(&device, AV_HWDEVICE_TYPE_VIDEOTOOLBOX, nil, nil, 0)
        }
        if let device { created.pointee.hw_device_ctx = av_buffer_ref(device) }
        created.pointee.get_format = { _, formats in
            var pointer = formats
            while let current = pointer?.pointee, current != AV_PIX_FMT_NONE {
                if current == AV_PIX_FMT_VIDEOTOOLBOX { return current }
                pointer = pointer?.advanced(by: 1)
            }
            return formats?.pointee ?? AV_PIX_FMT_NONE
        }
        return avcodec_open2(created, decoder, nil) >= 0
    }

    private func send(_ packet: UnsafeMutablePointer<AVPacket>) {
        guard let codec else { return }
        // AVERROR(EAGAIN) = -35 na Darwinu: nejdřív vybrat hotové snímky, pak paket znovu.
        if avcodec_send_packet(codec, packet) == -35 {
            receiveAll()
            _ = avcodec_send_packet(codec, packet)
        }
        receiveAll()
    }

    private func receiveAll() {
        guard let codec, let frame = av_frame_alloc() else { return }
        var framePointer: UnsafeMutablePointer<AVFrame>? = frame
        defer { av_frame_free(&framePointer) }
        while avcodec_receive_frame(codec, frame) >= 0 {
            defer { av_frame_unref(frame) }
            let raw = frame.pointee.best_effort_timestamp != Int64.min ? frame.pointee.best_effort_timestamp : frame.pointee.pts
            guard raw != Int64.min else { continue }
            let time = Double(raw) / 1_000_000
            guard time >= discardBefore,
                  frame.pointee.format == AV_PIX_FMT_VIDEOTOOLBOX.rawValue,
                  let opaque = frame.pointee.data.3 else { continue }
            let source = Unmanaged<CVPixelBuffer>.fromOpaque(opaque).takeUnretainedValue()
            guard let small = scaled(source) else { continue }
            enqueue(small, at: time)
        }
    }

    /// Zmenšení na šířku okna (VideoToolbox, na grafice), formát a barvy zůstanou.
    private func scaled(_ source: CVPixelBuffer) -> CVPixelBuffer? {
        let width = CVPixelBufferGetWidth(source), height = CVPixelBufferGetHeight(source)
        guard width > 0, height > 0 else { return nil }
        let scale = min(Double(Self.width) / Double(width), 1)
        let outWidth = max(Int(Double(width) * scale) & ~1, 16)
        let outHeight = max(Int(Double(height) * scale) & ~1, 16)
        let format = CVPixelBufferGetPixelFormatType(source)
        if pool == nil || poolKey != (outWidth, outHeight, format) {
            let attributes: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: format,
                kCVPixelBufferWidthKey as String: outWidth,
                kCVPixelBufferHeightKey as String: outHeight,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            ]
            pool = nil
            CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool)
            poolKey = (outWidth, outHeight, format)
        }
        if transfer == nil { VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &transfer) }
        guard let pool, let transfer else { return nil }
        var created: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &created)
        guard let destination = created,
              VTPixelTransferSessionTransferImage(transfer, from: source, to: destination) == noErr else { return nil }
        CVBufferPropagateAttachments(source, destination)
        return destination
    }

    private func enqueue(_ buffer: CVPixelBuffer, at time: Double) {
        var format: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: buffer, formatDescriptionOut: &format)
        guard let format else { return }
        var timing = CMSampleTimingInfo(duration: .invalid,
                                        presentationTimeStamp: CMTime(seconds: time, preferredTimescale: 90_000),
                                        decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: buffer, formatDescription: format,
                                                 sampleTiming: &timing, sampleBufferOut: &sample)
        guard let sample else { return }
        let renderer = layer.sampleBufferRenderer
        if renderer.status == .failed { renderer.flush() }
        renderer.enqueue(sample)
        lock.withLock {
            frames += 1
            last = buffer
        }
    }
}
