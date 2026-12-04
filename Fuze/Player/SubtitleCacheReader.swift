import Foundation
import Libavcodec
import Libavformat
import Libavutil

/// Titulky vložené ve videu (MKV) na minuty dopředu: přehrávač čte video s velkým předstihem
/// do vyrovnávací paměti a titulková stopa je v ní taky. Úsek mezipaměti se vypíše do souboru
/// (mpv `dump-cache`) a přečtou se z něj pakety titulků.
/// Druhé spojení na server ani data navíc to nepotřebuje.
final class SubtitleCacheReader: @unchecked Sendable {
    /// Zapíše úsek mezipaměti do souboru; vrací popis chyby, nebo nil.
    typealias Dump = @Sendable (_ start: Double, _ end: Double, _ path: String) -> String?

    private let dump: Dump
    private let queue = DispatchQueue(label: "fuze.subtitle-cache", qos: .utility)

    init(dump: @escaping Dump) {
        self.dump = dump
    }

    /// Titulky v úseku mezipaměti (čas videa), nebo nil, když se úsek nepodařilo přečíst.
    func cues(from start: Double, to end: Double) async -> [SubtitleCue]? {
        await withCheckedContinuation { continuation in
            queue.async {
                let file = FileManager.default.temporaryDirectory.appending(path: "fuze-subs-\(UUID().uuidString).mkv")
                defer { try? FileManager.default.removeItem(at: file) }
                guard self.dump(start, end, file.path) == nil else {
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(returning: Self.read(file.path, end: end))
            }
        }
    }

    /// Kodeky textových titulků; obrázkové (PGS, DVD) se přeložit nedají.
    private static let textCodecs: Set<UInt32> = [AV_CODEC_ID_SUBRIP.rawValue, AV_CODEC_ID_TEXT.rawValue,
                                                   AV_CODEC_ID_ASS.rawValue, AV_CODEC_ID_SSA.rawValue,
                                                   AV_CODEC_ID_WEBVTT.rawValue]

    private static func seconds(_ value: Int64, _ base: AVRational) -> Double {
        Double(value) * Double(base.num) / Double(max(base.den, 1))
    }

    /// Pakety titulků z vypsaného úseku. Výpis nemusí mít původní časy videa, ale končí přesně na
    /// konci úseku, takže posun se dopočítá z posledního snímku videa.
    static func read(_ path: String, end: Double) -> [SubtitleCue]? {
        var format: UnsafeMutablePointer<AVFormatContext>?
        guard avformat_open_input(&format, path, nil, nil) >= 0, let context = format else { return nil }
        defer { avformat_close_input(&format) }
        guard avformat_find_stream_info(context, nil) >= 0 else { return nil }
        var subtitleIndex: Int32 = -1
        var videoIndex: Int32 = -1
        var isASS = false
        for i in 0..<Int(context.pointee.nb_streams) {
            guard let stream = context.pointee.streams[i], let parameters = stream.pointee.codecpar else { continue }
            switch parameters.pointee.codec_type {
            case AVMEDIA_TYPE_SUBTITLE where subtitleIndex < 0 && textCodecs.contains(parameters.pointee.codec_id.rawValue):
                subtitleIndex = Int32(i)
                isASS = [AV_CODEC_ID_ASS.rawValue, AV_CODEC_ID_SSA.rawValue].contains(parameters.pointee.codec_id.rawValue)
            case AVMEDIA_TYPE_VIDEO where videoIndex < 0:
                videoIndex = Int32(i)
            default:
                // Zvuk se nečte, ať je to rychlejší.
                stream.pointee.discard = AVDISCARD_ALL
            }
        }
        guard subtitleIndex >= 0, let subtitleStream = context.pointee.streams[Int(subtitleIndex)] else { return [] }
        let subtitleBase = subtitleStream.pointee.time_base
        let videoBase = videoIndex >= 0 ? context.pointee.streams[Int(videoIndex)]?.pointee.time_base : nil

        guard let packet = av_packet_alloc() else { return nil }
        var packetPointer: UnsafeMutablePointer<AVPacket>? = packet
        defer { av_packet_free(&packetPointer) }
        var lastVideo = -Double.infinity
        var raw: [(start: Double, duration: Double, text: String)] = []
        while av_read_frame(context, packet) >= 0 {
            defer { av_packet_unref(packet) }
            let index = packet.pointee.stream_index
            let pts = packet.pointee.pts != Int64.min ? packet.pointee.pts : packet.pointee.dts
            guard pts != Int64.min else { continue }
            if index == videoIndex, let videoBase {
                lastVideo = max(lastVideo, seconds(pts + max(packet.pointee.duration, 0), videoBase))
            } else if index == subtitleIndex, let data = packet.pointee.data, packet.pointee.size > 0 {
                let bytes = UnsafeBufferPointer(start: UnsafePointer(data), count: Int(packet.pointee.size))
                let text = String(decoding: bytes, as: UTF8.self)
                raw.append((seconds(pts, subtitleBase), seconds(packet.pointee.duration, subtitleBase), text))
            }
        }
        // Posun časů výpisu vůči videu (u výpisu s původními časy vyjde ~0).
        var offset = lastVideo.isFinite ? end - lastVideo : 0
        if abs(offset) < 1.5 { offset = 0 }
        let sorted = raw.sorted { $0.start < $1.start }
        return sorted.enumerated().compactMap { index, item in
            let text = SubtitleText.normalize(SubtitleText.packetText(item.text, ass: isASS))
            guard !text.isEmpty else { return nil }
            let start = item.start + offset
            let next = index + 1 < sorted.count ? sorted[index + 1].start + offset : start + 4
            let duration = item.duration > 0 ? item.duration : min(max(next - start, 0.5), 6)
            return SubtitleCue(text: text, start: start, end: start + min(duration, 15))
        }
    }
}
