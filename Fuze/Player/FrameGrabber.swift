import CoreGraphics
import CoreVideo
import Foundation
import Libavcodec
import Libavformat
import Libavutil

/// Snímek obrazu z vyrovnávací paměti přehrávače: úsek mezipaměti se vypíše do souboru
/// (mpv `dump-cache`, jako u titulků a zvuku), dekóduje se z něj jeden klíčový snímek
/// a vezme se jen jas (stačí na rozpoznání textu). Na výstup přehrávače nesahá,
/// takže nevadí ani otočení displeje nebo obraz v obraze.
final class FrameGrabber: @unchecked Sendable {
    private let dump: AudioSnippetReader.Dump
    private let queue = DispatchQueue(label: "fuze.frame-grabber", qos: .utility)

    init(dump: @escaping AudioSnippetReader.Dump) {
        self.dump = dump
    }

    /// Šedotónový snímek z posledních pár sekund před `time` (nejbližší klíčový snímek).
    func frame(near time: Double, maxWidth: Int = 1280) async -> CGImage? {
        await withCheckedContinuation { continuation in
            queue.async {
                let file = FileManager.default.temporaryDirectory.appending(path: "fuze-frame-\(UUID().uuidString).mkv")
                defer { try? FileManager.default.removeItem(at: file) }
                guard self.dump(max(time - 6, 0), time + 0.5, file.path) == nil else {
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(returning: Self.decodeKeyframe(file.path, maxWidth: maxWidth))
            }
        }
    }

    /// Barevný snímek (NV12) pro vrstvu obrazu v obraze, zmenšený na šířku nejvýš `maxWidth`.
    func pixelBuffer(near time: Double, maxWidth: Int = 960) async -> CVPixelBuffer? {
        await withCheckedContinuation { continuation in
            queue.async {
                let file = FileManager.default.temporaryDirectory.appending(path: "fuze-frame-\(UUID().uuidString).mkv")
                defer { try? FileManager.default.removeItem(at: file) }
                guard self.dump(max(time - 6, 0), time + 0.5, file.path) == nil else {
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(returning: Self.withKeyframe(file.path) { Self.nv12($0, maxWidth: maxWidth) })
            }
        }
    }

    private static func decodeKeyframe(_ path: String, maxWidth: Int) -> CGImage? {
        withKeyframe(path) { luma($0, maxWidth: maxWidth) }
    }

    private static func withKeyframe<T>(_ path: String, _ body: (UnsafeMutablePointer<AVFrame>) -> T?) -> T? {
        var format: UnsafeMutablePointer<AVFormatContext>?
        guard avformat_open_input(&format, path, nil, nil) >= 0, let context = format else { return nil }
        defer { avformat_close_input(&format) }
        guard avformat_find_stream_info(context, nil) >= 0 else { return nil }
        var decoder: UnsafePointer<AVCodec>?
        let index = av_find_best_stream(context, AVMEDIA_TYPE_VIDEO, -1, -1, &decoder, 0)
        guard index >= 0, let decoder, let stream = context.pointee.streams[Int(index)] else { return nil }
        for i in 0..<Int(context.pointee.nb_streams) where Int32(i) != index {
            context.pointee.streams[i]?.pointee.discard = AVDISCARD_ALL
        }
        var codecContext = avcodec_alloc_context3(decoder)
        defer { avcodec_free_context(&codecContext) }
        guard let codec = codecContext, avcodec_parameters_to_context(codec, stream.pointee.codecpar) >= 0 else { return nil }
        codec.pointee.thread_count = 2
        guard avcodec_open2(codec, decoder, nil) >= 0 else { return nil }

        var packetPointer = av_packet_alloc()
        var framePointer = av_frame_alloc()
        defer {
            av_packet_free(&packetPointer)
            av_frame_free(&framePointer)
        }
        guard let packet = packetPointer, let frame = framePointer else { return nil }

        // Poslední klíčový snímek v úseku je nejblíž přehrávané pozici.
        var keyframe: UnsafeMutablePointer<AVPacket>? = nil
        defer { if keyframe != nil { av_packet_free(&keyframe) } }
        while av_read_frame(context, packet) >= 0 {
            defer { av_packet_unref(packet) }
            guard packet.pointee.stream_index == index, packet.pointee.flags & AV_PKT_FLAG_KEY != 0 else { continue }
            if keyframe == nil { keyframe = av_packet_alloc() } else { av_packet_unref(keyframe) }
            guard let keyframe, av_packet_ref(keyframe, packet) >= 0 else { return nil }
        }
        guard let keyframe else { return nil }
        guard avcodec_send_packet(codec, keyframe) >= 0 else { return nil }
        avcodec_send_packet(codec, nil)
        guard avcodec_receive_frame(codec, frame) >= 0 else { return nil }
        defer { av_frame_unref(frame) }
        return body(frame)
    }

    /// YUV 4:2:0 (8/10 bit, planární i NV12/P010) → 8bit NV12, zmenšení vynecháním pixelů.
    private static func nv12(_ frame: UnsafeMutablePointer<AVFrame>, maxWidth: Int) -> CVPixelBuffer? {
        let width = Int(frame.pointee.width), height = Int(frame.pointee.height)
        guard width > 0, height > 0, let descriptor = av_pix_fmt_desc_get(AVPixelFormat(frame.pointee.format)),
              descriptor.pointee.log2_chroma_w == 1, descriptor.pointee.log2_chroma_h == 1,
              descriptor.pointee.nb_components >= 3 else { return nil }
        let depth = Int(descriptor.pointee.comp.0.depth)
        let shift = Int(descriptor.pointee.comp.0.shift)
        let bytes = depth > 8 ? 2 : 1
        let semiPlanar = descriptor.pointee.comp.1.plane == descriptor.pointee.comp.2.plane
        let step = max(1, Int((Double(width) / Double(maxWidth)).rounded(.up)))
        let outWidth = (width / step) & ~1, outHeight = (height / step) & ~1
        guard outWidth > 0, outHeight > 0 else { return nil }
        var created: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()] as CFDictionary
        CVPixelBufferCreate(nil, outWidth, outHeight, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attributes, &created)
        guard let buffer = created, let yPlane = frame.pointee.data.0, let cbPlane = frame.pointee.data.1 else { return nil }
        let crPlane = frame.pointee.data.2
        let yStride = Int(frame.pointee.linesize.0), cStride = Int(frame.pointee.linesize.1)
        let crStride = Int(frame.pointee.linesize.2)
        func sample(_ row: UnsafeMutablePointer<UInt8>, _ index: Int) -> UInt8 {
            guard bytes == 2 else { return row[index] }
            let value = Int(row[index * 2]) | Int(row[index * 2 + 1]) << 8
            return UInt8(min(255, value >> (shift + depth - 8)))
        }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let outY = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)?.assumingMemoryBound(to: UInt8.self),
              let outC = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let outYStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let outCStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
        for y in 0..<outHeight {
            let row = yPlane + (y * step) * yStride
            let out = outY + y * outYStride
            for x in 0..<outWidth { out[x] = sample(row, x * step) }
        }
        for cy in 0..<(outHeight / 2) {
            let out = outC + cy * outCStride
            let cbRow = cbPlane + (cy * step) * cStride
            for cx in 0..<(outWidth / 2) {
                let source = cx * step
                if semiPlanar {
                    out[cx * 2] = sample(cbRow, source * 2)
                    out[cx * 2 + 1] = sample(cbRow, source * 2 + 1)
                } else if let crPlane {
                    out[cx * 2] = sample(cbRow, source)
                    out[cx * 2 + 1] = sample(crPlane + (cy * step) * crStride, source)
                }
            }
        }
        return buffer
    }

    /// Jasová složka (Y) jako 8bitový šedotónový obrázek, zmenšená vynecháním pixelů.
    private static func luma(_ frame: UnsafeMutablePointer<AVFrame>, maxWidth: Int) -> CGImage? {
        let width = Int(frame.pointee.width), height = Int(frame.pointee.height)
        guard width > 0, height > 0, let plane = frame.pointee.data.0 else { return nil }
        let stride = Int(frame.pointee.linesize.0)
        guard let descriptor = av_pix_fmt_desc_get(AVPixelFormat(frame.pointee.format)) else { return nil }
        let depth = Int(descriptor.pointee.comp.0.depth)
        let bytes = depth > 8 ? 2 : 1
        let step = max(1, Int((Double(width) / Double(maxWidth)).rounded(.up)))
        let outWidth = width / step, outHeight = height / step
        var pixels = [UInt8](repeating: 0, count: outWidth * outHeight)
        for y in 0..<outHeight {
            let row = plane + (y * step) * stride
            for x in 0..<outWidth {
                let offset = x * step * bytes
                if bytes == 1 {
                    pixels[y * outWidth + x] = row[offset]
                } else {
                    let value = Int(row[offset]) | Int(row[offset + 1]) << 8
                    pixels[y * outWidth + x] = UInt8(min(255, value >> (depth - 8)))
                }
            }
        }
        guard let provider = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
        return CGImage(width: outWidth, height: outHeight, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: outWidth,
                       space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}
