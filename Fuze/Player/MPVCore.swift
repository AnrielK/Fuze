import Foundation
import QuartzCore
import AVFoundation
#if canImport(Libmpv)
import Libmpv
#else
import MPVKit
#endif

struct Track: Identifiable, Hashable {
    let id: Int
    let type: String
    let label: String
    let selected: Bool
    /// Cesta k souboru u externích titulků (přidaných přes `sub-add`); vložené stopy ji nemají.
    var externalFile: String? = nil
    /// Kodek stopy (u titulků subrip/ass = text, hdmv_pgs_subtitle = obrázky).
    var codec: String? = nil
    /// Kód jazyka stopy, jak ho hlásí mpv (cs, cze, eng…).
    var lang: String? = nil

    /// Textové titulky (dají se číst a překládat), ne obrázkové.
    var isTextSubtitle: Bool {
        guard type == "sub", let codec else { return false }
        return ["subrip", "srt", "ass", "ssa", "webvtt", "text", "mov_text"].contains(codec.lowercased())
    }
}

enum PlayerEvent {
    case time(Double)
    case duration(Double)
    case paused(Bool)
    case buffering(Bool)
    case tracks([Track])
    case loaded
    case ended
    case failed(String)
    /// Rozměry obrazu a přenosová funkce (pq / hlg znamená HDR).
    case video(width: Int, height: Int, gamma: String)
    /// Po přeskoku nebo obnově obrazu je k dispozici nový snímek.
    case restarted
    /// Text aktuálních titulků a jejich začátek a konec (s posunem `sub-delay`).
    case subtitle(String, start: Double?, end: Double?)
}

/// Kam mpv kreslí: Metal (běžné přehrávání, HDR) nebo do paměti pro obraz v obraze.
enum VideoOutput {
    /// `pip` je připravené kreslení do paměti, na které se přepne výstup pro obraz v obraze.
    case metal(CAMetalLayer, hdr: Bool, pip: SampleBufferRenderer?)
    case software(SampleBufferRenderer)
    /// `vo=avfoundation` (fork MPVKit): mpv posílá snímky z VideoToolboxu rovnou do vrstvy,
    /// se kterou pracuje systémové PiP. Žádné přepínání výstupu, PiP jede i na pozadí.
    case avfoundation(AVSampleBufferDisplayLayer)
}

/// Tenká obálka nad libmpv. Všechna volání po spuštění jsou asynchronní, aby neblokovala hlavní vlákno.
/// Instanci mpv ničí výhradně vlákno událostí po události shutdown.
final class MPVCore {
    private var handle: OpaquePointer?
    /// Synchronní příkazy z jiných vláken (výpis mezipaměti) nesmí běžet souběžně se zničením jádra.
    private let lifetime = Lifetime()

    private final class Lifetime: @unchecked Sendable {
        let lock = NSLock()
        var mpv: OpaquePointer?
    }
    private var renderer: SampleBufferRenderer?

    /// Volá se na hlavním vlákně.
    init?(output: VideoOutput, url: URL, headers: [String: String], start: Double,
          languages: [String], extra: [String: String] = [:],
          onEvent: @escaping @MainActor (PlayerEvent) -> Void) {
        guard let mpv = mpv_create() else { return nil }

        // Vyrovnávací paměť jako v iOS-SCC: velký buffer dopředu i kus dozadu, omezený jen velikostí.
        // Po přepnutí výstupu (PiP) nebo skoku zpátky se pak čte z paměti, ne ze sítě.
        let ahead = Self.bufferMB
        var options = [
            "video-rotate": "no",
            "ytdl": "no",
            "subs-fallback": "yes",
            "cache": "yes",
            "cache-secs": "36000",
            "demuxer-max-bytes": "\(ahead)MiB",
            "demuxer-max-back-bytes": "\(max(8, ahead / 3))MiB",
            "demuxer-readahead-secs": "20",
            "network-timeout": "20",
        ]
        let keepAlive: AnyObject
        switch output {
        case .metal(let layer, let hdr, let pip):
            self.renderer = pip
            var wid = Int64(Int(bitPattern: Unmanaged.passUnretained(layer).toOpaque()))
            mpv_set_option(mpv, "wid", MPV_FORMAT_INT64, &wid)
            options["vo"] = "gpu-next"
            options["gpu-api"] = "vulkan"
            options["gpu-context"] = "moltenvk"
            options["hwdec"] = "videotoolbox"
            // HDR passthrough: libplacebo požádá displej o HDR10/HLG výstup místo mapování do SDR.
            // Volba se nedá měnit za běhu, proto se nastavuje při spuštění.
            options["target-colorspace-hint"] = hdr ? "yes" : "no"
            keepAlive = layer
        case .software(let renderer):
            options["vo"] = "libmpv"
            options["hwdec"] = "videotoolbox-copy"
            options["sw-fast"] = "yes"
            self.renderer = renderer
            keepAlive = renderer
        case .avfoundation(let layer):
            var wid = Int64(Int(bitPattern: Unmanaged.passUnretained(layer).toOpaque()))
            mpv_set_option(mpv, "wid", MPV_FORMAT_INT64, &wid)
            options["vo"] = "avfoundation"
            mpv_set_option_string(mpv, "vo", "avfoundation")
            // V přehrávači kreslí titulky vlastní vrstva nad videem (ostré, v pruhu pod obrazem,
            // video jde z VideoToolboxu beze změny, HDR zůstane). Skládání do snímku převádí každý
            // snímek přes Core Image (vybledlé HDR) a klade titulky do rozměru snímku, proto se
            // zapíná jen na dobu okna PiP (`avfoundation-pip-composite-osd`, MPVPlayer.setPiPSubtitles).
            mpv_set_option_string(mpv, "avfoundation-composite-osd", "no")
            mpv_set_option_string(mpv, "avfoundation-pip-composite-osd", "no")
            options["hwdec"] = "videotoolbox"
            options["hwdec-codecs"] = "all"
            options["hwdec-software-fallback"] = "yes"
            keepAlive = layer
        }
        // Zvuk (vlastní MPVKit z edde746/mpv-build, Modules/MPVKit): AC-3 a E-AC-3 jdou nedekódované
        // do systémového dekodéru Dolby (Atmos na AirPods, vestavěných reproduktorech i přes AirPlay),
        // od iOS 26 TrueHD Atmos a DTS:X jako prostorový zvuk (výstup `spatial`). Vícekanálové PCM
        // dostane systém se všemi kanály (prostorový zvuk), AudioUnit jen jako záloha.
        options["ao"] = Self.audioOutput
        options["audio-spdif"] = PlaybackPreferences.audioPassthrough ? Self.passthroughCodecs : ""
        // Bez výhradní relace (MixWithOthers) systém nedá Now Playing ani ovládání ze zamčené obrazovky.
        options["audio-exclusive"] = "yes"
        if !languages.isEmpty {
            options["alang"] = languages.joined(separator: ",")
            options["slang"] = languages.joined(separator: ",")
        }
        if start > 0 { options["start"] = String(Int(start)) }
        options.merge(extra) { $1 }
        for (name, value) in options { mpv_set_option_string(mpv, name, value) }

        guard mpv_initialize(mpv) >= 0 else {
            mpv_terminate_destroy(mpv)
            return nil
        }
        if let renderer, !renderer.attach(mpv) {
            if case .software = output {
                mpv_terminate_destroy(mpv)
                return nil
            }
            // Bez kreslení do paměti jen nebude obraz v obraze.
            self.renderer = nil
        }
        handle = mpv
        lifetime.mpv = mpv

        mpv_observe_property(mpv, 0, "time-pos", MPV_FORMAT_DOUBLE)
        mpv_observe_property(mpv, 0, "duration", MPV_FORMAT_DOUBLE)
        mpv_observe_property(mpv, 0, "pause", MPV_FORMAT_FLAG)
        mpv_observe_property(mpv, 0, "paused-for-cache", MPV_FORMAT_FLAG)
        mpv_observe_property(mpv, 0, "vo-configured", MPV_FORMAT_FLAG)
        mpv_observe_property(mpv, 0, "track-list", MPV_FORMAT_NONE)
        mpv_observe_property(mpv, 0, "aid", MPV_FORMAT_NONE)
        mpv_observe_property(mpv, 0, "sid", MPV_FORMAT_NONE)
        mpv_observe_property(mpv, 0, "video-params/gamma", MPV_FORMAT_NONE)
        mpv_observe_property(mpv, 0, "dwidth", MPV_FORMAT_NONE)
        mpv_observe_property(mpv, 0, "dheight", MPV_FORMAT_NONE)
        if extra["sub-visibility"] == "no" { mpv_observe_property(mpv, 0, "sub-text", MPV_FORMAT_NONE) }

        // Vrstva musí žít, dokud běží mpv, proto ji vlákno drží.
        let lifetime = self.lifetime
        Thread.detachNewThread {
            Self.eventLoop(mpv, lifetime: lifetime, onEvent: onEvent)
            withExtendedLifetime(keepAlive) {}
        }

        // Každá hlavička se přidává zvlášť, takže čárky v hodnotě nevadí.
        for (key, value) in headers where !(key + value).contains(where: \.isNewline) {
            command(["change-list", "http-header-fields", "append", "\(key): \(value)"])
        }
        command(["loadfile", url.absoluteString])
    }

    func command(_ args: [String]) {
        guard let handle else { return }
        var pointers: [UnsafePointer<CChar>?] = args.map { UnsafePointer(strdup($0)) }
        pointers.append(nil)
        defer { pointers.forEach { free(UnsafeMutablePointer(mutating: $0)) } }
        mpv_command_async(handle, 0, &pointers)
    }

    /// Zapíše úsek mezipaměti (čas videa v sekundách) do souboru, formát podle přípony (.mkv).
    /// Synchronní, volá se z pozadí; vrací popis chyby, nebo nil.
    func dumpCache(from start: Double, to end: Double, path: String) -> String? {
        lifetime.lock.withLock {
            guard let mpv = lifetime.mpv else { return "přehrávač skončil" }
            let args = ["dump-cache", String(format: "%.3f", start), String(format: "%.3f", end), path]
            var pointers: [UnsafePointer<CChar>?] = args.map { UnsafePointer(strdup($0)) }
            pointers.append(nil)
            defer { pointers.forEach { free(UnsafeMutablePointer(mutating: $0)) } }
            let status = mpv_command(mpv, &pointers)
            return status < 0 ? String(cString: mpv_error_string(status)) : nil
        }
    }

    /// Aktuální snímek videa (bez titulků) přes `screenshot-raw`. Synchronní, volá se z pozadí.
    /// U výstupu AVFoundation jinak obraz z vrstvy přečíst nejde.
    func screenshot() -> CGImage? {
        lifetime.lock.withLock {
            guard let mpv = lifetime.mpv else { return nil }
            let args = ["screenshot-raw", "video", "bgr0"]
            var pointers: [UnsafePointer<CChar>?] = args.map { UnsafePointer(strdup($0)) }
            pointers.append(nil)
            defer { pointers.forEach { free(UnsafeMutablePointer(mutating: $0)) } }
            var result = mpv_node()
            guard mpv_command_ret(mpv, &pointers, &result) >= 0 else { return nil }
            defer { mpv_free_node_contents(&result) }
            guard result.format == MPV_FORMAT_NODE_MAP, let list = result.u.list?.pointee else { return nil }
            var width = 0, height = 0, stride = 0
            var bytes: Data?
            for i in 0..<Int(list.num) {
                guard let key = list.keys?[i] else { continue }
                let value = list.values[i]
                switch String(cString: key) {
                case "w": width = Int(value.u.int64)
                case "h": height = Int(value.u.int64)
                case "stride": stride = Int(value.u.int64)
                case "data":
                    if value.format == MPV_FORMAT_BYTE_ARRAY, let array = value.u.ba?.pointee, let data = array.data {
                        bytes = Data(bytes: data, count: array.size)
                    }
                default: break
                }
            }
            guard width > 0, height > 0, stride >= width * 4, let bytes, bytes.count >= stride * height,
                  let provider = CGDataProvider(data: bytes as CFData) else { return nil }
            // bgr0 = bajty B,G,R,x → 32bitové little-endian XRGB.
            return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: stride,
                           space: CGColorSpaceCreateDeviceRGB(),
                           bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue
                                                    | CGBitmapInfo.byteOrder32Little.rawValue),
                           provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        }
    }

    /// Kam až (čas videa) sahá načtená vyrovnávací paměť. Volá se z pozadí.
    func cacheEnd() -> Double? {
        lifetime.lock.withLock {
            guard let mpv = lifetime.mpv, let value = mpv_get_property_string(mpv, "demuxer-cache-time") else { return nil }
            defer { mpv_free(value) }
            return Double(String(cString: value))
        }
    }

    func set(_ name: String, _ value: String) {
        command(["set", name, value])
    }

    /// Výstupy zvuku v pořadí, v jakém je mpv zkouší; každý odmítne, co neumí.
    static var audioOutput: String {
        if #available(iOS 26, *) { return "spatial,avfoundation,audiounit" }
        return "avfoundation,audiounit"
    }

    /// Formáty, které jdou do systému nedekódované (`audio-spdif`).
    static var passthroughCodecs: String {
        if #available(iOS 26, *) { return "ac3,eac3,truehd,dts-hd" }
        return "ac3,eac3"
    }

    /// Zapne/vypne průchod Dolby (systémový dekodér hraje vždy rychlostí 1×, takže při jiné
    /// rychlosti musí mpv zvuk dekódovat sám). Stopa se kvůli tomu na okamžik znovu otevře.
    func setPassthrough(_ enabled: Bool) {
        let codecs = enabled ? Self.passthroughCodecs : ""
        guard string("audio-spdif") != codecs else { return }
        set("audio-spdif", codecs)
        guard let aid = string("aid"), aid != "no", Int(aid) != nil else { return }
        command(["set", "aid", "no"])
        command(["set", "aid", aid])
    }

    /// Nastaví vlastnost hned a řekne, jestli ji mpv přijal (třeba neznámý filtr ne).
    func setNow(_ name: String, _ value: String) -> Bool {
        guard let handle else { return false }
        return mpv_set_property_string(handle, name, value) >= 0
    }

    /// Okamžitá hodnota vlastnosti (volá se jen občas z hlavního vlákna).
    func string(_ name: String) -> String? {
        guard let handle, let value = mpv_get_property_string(handle, name) else { return nil }
        defer { mpv_free(value) }
        return String(cString: value)
    }

    /// Nová vrstva pro Metal výstup; projeví se při dalším založení výstupu.
    func setLayer(_ layer: CAMetalLayer) {
        command(["set", "wid", String(Int(bitPattern: Unmanaged.passUnretained(layer).toOpaque()))])
    }

    static let bufferKey = "playerBufferMB"
    static let bufferOptions = [64, 96, 256, 512, 1024]
    static var bufferMB: Int {
        let value = UserDefaults.standard.integer(forKey: bufferKey)
        return value > 0 ? value : 96
    }

    var supportsSoftwareOutput: Bool { renderer != nil }

    func shutdown() {
        // Kreslení do paměti se musí ukončit dřív, než se zničí jádro.
        renderer?.detach()
        renderer = nil
        command(["quit"])
        handle = nil
    }

    private static func eventLoop(_ mpv: OpaquePointer, lifetime: Lifetime,
                                  onEvent: @escaping @MainActor (PlayerEvent) -> Void) {
        func send(_ event: PlayerEvent) {
            DispatchQueue.main.async { MainActor.assumeIsolated { onEvent(event) } }
        }

        while true {
            guard let pointer = mpv_wait_event(mpv, -1) else { continue }
            let event = pointer.pointee

            switch event.event_id {
            case MPV_EVENT_SHUTDOWN:
                lifetime.lock.withLock {
                    lifetime.mpv = nil
                    mpv_terminate_destroy(mpv)
                }
                return
            case MPV_EVENT_FILE_LOADED:
                send(.loaded)
            case MPV_EVENT_PLAYBACK_RESTART:
                send(.restarted)
            case MPV_EVENT_END_FILE:
                guard let data = event.data else { break }
                let end = data.assumingMemoryBound(to: mpv_event_end_file.self).pointee
                if end.reason == MPV_END_FILE_REASON_ERROR {
                    send(.failed(String(cString: mpv_error_string(end.error))))
                } else if end.reason == MPV_END_FILE_REASON_EOF {
                    send(.ended)
                }
            case MPV_EVENT_PROPERTY_CHANGE:
                guard let data = event.data else { break }
                let property = data.assumingMemoryBound(to: mpv_event_property.self).pointee
                let name = String(cString: property.name)
                if ["track-list", "aid", "sid"].contains(name) {
                    send(.tracks(tracks(mpv)))
                } else if name == "sub-text" {
                    send(.subtitle(string(mpv, "sub-text") ?? "",
                                   start: string(mpv, "sub-start").flatMap(Double.init),
                                   end: string(mpv, "sub-end").flatMap(Double.init)))
                } else if ["video-params/gamma", "dwidth", "dheight"].contains(name) {
                    send(.video(width: string(mpv, "dwidth").flatMap(Int.init) ?? 0,
                                height: string(mpv, "dheight").flatMap(Int.init) ?? 0,
                                gamma: string(mpv, "video-params/gamma") ?? ""))
                } else if property.format == MPV_FORMAT_DOUBLE, let value = property.data {
                    let number = value.assumingMemoryBound(to: Double.self).pointee
                    send(name == "duration" ? .duration(number) : .time(number))
                } else if property.format == MPV_FORMAT_FLAG, let value = property.data {
                    let flag = value.assumingMemoryBound(to: Int32.self).pointee != 0
                    if name == "vo-configured" {
                        // Výstup má první snímek (třeba po návratu z obrazu v obraze).
                        if flag { send(.restarted) }
                    } else {
                        send(name == "pause" ? .paused(flag) : .buffering(flag))
                    }
                }
            default:
                break
            }
        }
    }

    private static func string(_ mpv: OpaquePointer, _ name: String) -> String? {
        guard let value = mpv_get_property_string(mpv, name) else { return nil }
        defer { mpv_free(value) }
        return String(cString: value)
    }

    private static func tracks(_ mpv: OpaquePointer) -> [Track] {
        let count = string(mpv, "track-list/count").flatMap(Int.init) ?? 0
        return (0..<count).compactMap { index in
            let prefix = "track-list/\(index)/"
            guard let id = string(mpv, prefix + "id").flatMap(Int.init),
                  let type = string(mpv, prefix + "type") else { return nil }
            let language = string(mpv, prefix + "lang").map { code in
                Locale.current.localizedString(forLanguageCode: code) ?? code
            }
            let parts = [language, string(mpv, prefix + "title"), string(mpv, prefix + "codec")].compactMap { $0 }
            return Track(id: id, type: type,
                         label: parts.isEmpty ? "Stopa \(id)" : parts.joined(separator: " · "),
                         selected: string(mpv, prefix + "selected") == "yes",
                         externalFile: string(mpv, prefix + "external") == "yes"
                            ? string(mpv, prefix + "external-filename") : nil,
                         codec: string(mpv, prefix + "codec"),
                         lang: string(mpv, prefix + "lang"))
        }
    }
}
