import UIKit
import AVKit
import Combine
import Observation
@_implementationOnly import AetherEngine

/// Obal AetherEngine pro SwiftUI: stav z jeho Combine publisherů, ovládání a obraz v obraze.
@MainActor @Observable
public final class AetherHost: NSObject {
    public struct Track: Identifiable {
        public let id: Int
        /// Jazyk / název stopy.
        public let name: String
        /// Kodek, kanály, příznaky (menším písmem pod názvem).
        public let detail: String
    }

    public internal(set) var time = 0.0
    public internal(set) var duration = 0.0
    public internal(set) var isPlaying = false
    public internal(set) var isBuffering = true
    public internal(set) var hasEnded = false
    public var error: String?
    public internal(set) var audioTracks: [Track] = []
    public internal(set) var subtitleTracks: [Track] = []
    public internal(set) var activeAudio: Int?
    public internal(set) var activeSubtitle: Int?
    public internal(set) var cueText = ""
    public internal(set) var cueImage: CGImage?
    public internal(set) var pipAvailable = false
    public internal(set) var routeName = "…"
    /// Diagnostika krytu při návratu z PiP (kolik snímků se podložilo).
    public internal(set) var coverInfo: String?
    /// Proč engine zvolil cestu přehrávání (z jeho logu), pro diagnostiku. Vybírá ji sám:
    /// AVPlayer vynutit nejde, jen software (LoadOptions.preferredDecodePath).
    public internal(set) var routeReason: String?

    /// Engine se drží jako AnyObject: typy AetherEngine nesmí být v rozložení veřejné třídy
    /// (import je jen interní).
    @ObservationIgnored private let engineObject: AnyObject?
    var engine: AetherEngine? { engineObject as? AetherEngine }
    /// Při odchodu na plochu otevřít okno PiP samo (Nastavení aplikace).
    @ObservationIgnored public var autoPiP = true
    @ObservationIgnored private var cancellables: Set<AnyCancellable> = []
    private struct Cue {
        let start: Double
        let end: Double
        let text: String?
        let image: CGImage?
    }
    @ObservationIgnored private var cues: [Cue] = []
    @ObservationIgnored private var pip: AVPictureInPictureController?
    @ObservationIgnored private var pipLayer: AnyObject?
    @ObservationIgnored private var addedSubtitles = Set<String>()
    /// Plocha s obrazem enginu a krytem pro návrat z PiP.
    @ObservationIgnored weak var surface: AetherSurfaceView?
    @ObservationIgnored var liveCover: Task<Void, Never>?
    @ObservationIgnored var coverOutput: AVPlayerItemVideoOutput?
    @ObservationIgnored weak var coverItem: AVPlayerItem?
    @ObservationIgnored var coverFrames = 0
    @ObservationIgnored var coverGeneration = 0
    @ObservationIgnored var coverCompletion: ((Bool) -> Void)?
    @ObservationIgnored var restoring = false
    @ObservationIgnored var restoredFromBackground = false

    public override init() {
        let engine = try? AetherEngine()
        self.engineObject = engine
        super.init()
        EngineLog.handler = { [weak self] line in
            guard let reason = RouteLog.shared.feed(line) else { return }
            Task { @MainActor in self?.routeReason = reason }
        }
        guard let engine else {
            error = "AetherEngine se nepodařilo spustit."
            return
        }
        engine.nativeAudioSessionActivationEnabled = true
        engine.$state.sink { [weak self] state in self?.apply(state) }.store(in: &cancellables)
        engine.$isBuffering.sink { [weak self] in self?.isBuffering = $0 }.store(in: &cancellables)
        engine.$duration.sink { [weak self] in self?.duration = $0 }.store(in: &cancellables)
        engine.clock.$currentTime.sink { [weak self] in self?.time = $0 }.store(in: &cancellables)
        engine.clock.$sourceTime.sink { [weak self] in self?.updateCue(at: $0) }.store(in: &cancellables)
        engine.$subtitleCues.sink { [weak self] cues in
            self?.cues = cues.map { cue in
                switch cue.body {
                case .text(let text): Cue(start: cue.startTime, end: cue.endTime, text: text, image: nil)
                case .richText(let runs): Cue(start: cue.startTime, end: cue.endTime, text: runs.map(\.text).joined(), image: nil)
                case .image(let picture): Cue(start: cue.startTime, end: cue.endTime, text: nil, image: picture.cgImage)
                }
            }
            self?.updateCue(at: engine.clock.sourceTime)
        }.store(in: &cancellables)
        engine.$audioTracks.sink { [weak self] in self?.audioTracks = $0.map(Self.track) }.store(in: &cancellables)
        engine.$subtitleTracks.sink { [weak self] in self?.subtitleTracks = $0.map(Self.track) }.store(in: &cancellables)
        engine.$activeAudioTrackIndex.sink { [weak self] in self?.activeAudio = $0 }.store(in: &cancellables)
        engine.$activeSubtitleTrackIndex.sink { [weak self] in self?.activeSubtitle = $0 }.store(in: &cancellables)
        engine.$videoRoute.sink { [weak self] route in
            let name: String
            switch route {
            case .loopback: name = "AVPlayer (HLS)"
            case .remoteBypass: name = "AVPlayer"
            case .software: name = "software"
            case .audio: name = "zvuk"
            default: name = "…"
            }
            self?.routeName = name
            self?.rebuildPiP()
        }.store(in: &cancellables)
        engine.$softwarePiPSource.sink { [weak self] _ in
            Task { @MainActor in self?.rebuildPiP() }
        }.store(in: &cancellables)
        engine.$hasFirstFrameReadyForDisplay.sink { [weak self] ready in
            if ready { Task { @MainActor in self?.rebuildPiP() } }
        }.store(in: &cancellables)
    }

    private static func track(_ info: TrackInfo) -> Track {
        let language = info.language.flatMap { Locale.current.localizedString(forLanguageCode: $0)?.capitalized }
        let name = language ?? (info.name.isEmpty ? "Stopa \(info.id)" : info.name)
        var detail: [String] = []
        if !info.name.isEmpty, info.name != name { detail.append(info.name) }
        if !info.codec.isEmpty { detail.append(info.codec.uppercased()) }
        if info.channels > 0 { detail.append(info.channels == 6 ? "5.1" : info.channels == 8 ? "7.1" : "\(info.channels) ch") }
        if info.isAtmos { detail.append("Atmos") }
        if info.isForced { detail.append("vynucené") }
        if info.isHearingImpaired { detail.append("pro neslyšící") }
        if info.isExternal { detail.append("externí") }
        return Track(id: info.id, name: name, detail: detail.joined(separator: " · "))
    }

    private func apply(_ state: PlaybackState) {
        isPlaying = state == .playing
        if state == .ended { hasEnded = true }
        if case .error(let message) = state { error = message }
        if state == .playing || state == .paused { isBuffering = engine?.isBuffering ?? false }
        pip?.invalidatePlaybackState()
    }

    private func updateCue(at time: Double) {
        let active = cues.filter { $0.start <= time && time < $0.end }
        let lines = active.compactMap(\.text)
        let image = active.last(where: { $0.image != nil })?.image
        let text = lines.joined(separator: "\n")
        if text != cueText { cueText = text }
        if image !== cueImage { cueImage = image }
    }

    /// Soubor titulků pro přehrávač (doplněk, OpenSubtitles); místní i http(s).
    public struct SubtitleFile: Sendable {
        public let url: URL
        public let name: String
        public let language: String
        public init(url: URL, name: String, language: String) {
            self.url = url
            self.name = name
            self.language = language
        }
    }

    /// - `subtitles`: titulky známé před spuštěním; jen ty (a vložené ve videu) se dostanou
    ///   i do okna PiP (WebVTT rendice v HLS pro AVPlayer).
    /// - `select`: index v `subtitles`, který se rovnou zapne; jinak podle `languages`.
    public func load(url: URL, headers: [String: String], start: Double?,
                     subtitles: [SubtitleFile] = [], select: Int? = nil, languages: [String] = []) async {
        guard let engine else { return }
        routeReason = "čekám na rozhodnutí enginu… (když zůstane, log enginu do appky nechodí)"
        RouteLog.shared.restart()
        var options = LoadOptions(httpHeaders: headers)
        options.prepareNativeSubtitles = true
        options.externalSubtitles = subtitles.map(Self.track)
        options.nativeSubtitlePreferredLanguages = languages
        if let select, subtitles.indices.contains(select) {
            options.initialSubtitleTrackID = AetherEngine.externalSubtitleTrackIDBase + select
        } else {
            options.preferredSubtitleLanguages = languages
        }
        for file in subtitles { addedSubtitles.insert(file.url.absoluteString) }
        do {
            try await engine.load(url: url, startPosition: (start ?? 0) > 5 ? start : nil, options: options)
            engine.play()
        } catch is CancellationError {
        } catch {
            self.error = "Video nejde přehrát: \(error.localizedDescription)"
        }
    }

    /// Titulky přidané za běhu. Aby byly vidět i v okně PiP, přehrávač se na místě znovu sestaví
    /// (krátké přerušení); na softwarové cestě to není potřeba, titulky do okna skládá engine.
    public func addSubtitle(_ file: SubtitleFile, select: Bool) async {
        guard let engine, !addedSubtitles.contains(file.url.absoluteString) else { return }
        addedSubtitles.insert(file.url.absoluteString)
        let info = engine.addExternalSubtitleTrack(Self.track(file))
        guard select else { return }
        engine.selectSubtitleTrack(index: info.id)
        if engine.videoRoute == .loopback {
            try? await engine.reloadAtCurrentPosition()
        }
    }

    private static func track(_ file: SubtitleFile) -> ExternalSubtitleTrack {
        // Hlavičky streamu cizímu serveru titulků neposílat.
        ExternalSubtitleTrack(url: file.url, name: file.name, language: file.language,
                              httpHeaders: file.url.isFileURL ? nil : [:])
    }

    /// Obraz a zvuk pro diagnostiku (jako u přehrávače MPV): kodek, rozlišení, HDR / Dolby Vision,
    /// kdo dekóduje, a jak se doručuje zvuk.
    public func formatDiagnostics() -> String {
        guard let engine, engine.sourceVideoWidth > 0 || !engine.audioTracks.isEmpty else { return "" }
        var video = [engine.sourceVideoCodecName ?? "?"]
        if engine.sourceVideoWidth > 0 { video.append("\(engine.sourceVideoWidth)×\(engine.sourceVideoHeight)") }
        if let bits = engine.sourceVideoStreamFormat?.bitDepth { video.append("\(bits) bit") }
        switch engine.sourceVideoFormat {
        case .sdr: video.append("SDR")
        case .hdr10: video.append("HDR10 (PQ)")
        case .hdr10Plus: video.append("HDR10+")
        case .hlg: video.append("HLG")
        case .dolbyVision:
            var dv = "Dolby Vision" + (engine.sourceDVProfile.map { " P\($0)" } ?? "")
            if engine.dolbyVisionConversion != nil { dv += " → 8.1" }
            video.append(dv)
        }
        if engine.sourceVideoFormat != engine.videoFormat {
            video.append("na displeji \(Self.name(engine.videoFormat))")
        }
        let decoder: String = switch engine.videoRoute {
        case .loopback, .remoteBypass: "dekodér hardware (AVPlayer)"
        case .software: engine.decodedVideoFormat == nil ? "dekodér software" : "dekodér software (FFmpeg)"
        default: "dekodér …"
        }
        video.append(decoder)

        var audio: [String] = []
        if let track = engine.audioTracks.first(where: { $0.id == activeAudio }) ?? engine.audioTracks.first {
            audio.append(track.codec)
            if track.channels > 0 { audio.append("\(track.channels) k.") }
        }
        let delivery: String = switch engine.audioDelivery {
        case .streamCopy: "beze změny do systému (Atmos zůstane)"
        case .bridged: "převod (bezztrátově kanály, bez Atmos objektů)"
        case .decoded: "dekóduje FFmpeg do PCM"
        case .noAudioInSource: "video bez zvuku"
        case .droppedNoPipeline: "zvuk nejde přehrát"
        case .none: "…"
        default: "systém (AVPlayer)"
        }
        audio.append(delivery)
        return "obraz: " + video.joined(separator: " · ") + "\nzvuk: " + (audio.isEmpty ? "-" : audio.joined(separator: " · "))
    }

    private static func name(_ format: VideoFormat) -> String {
        switch format {
        case .sdr: "SDR"
        case .hdr10: "HDR10"
        case .hdr10Plus: "HDR10+"
        case .hlg: "HLG"
        case .dolbyVision: "Dolby Vision"
        }
    }

    public private(set) var rate: Float = 1
    public func setRate(_ value: Float) {
        rate = value
        engine?.setRate(value)
    }

    public func togglePause() {
        guard let engine else { return }
        engine.state == .playing ? engine.pause() : engine.play()
    }

    public func skip(_ seconds: Double) { seek(to: max(time + seconds, 0)) }

    public func seek(to seconds: Double) {
        guard let engine else { return }
        time = seconds
        Task { await engine.seek(to: seconds) }
    }

    public func selectAudio(_ index: Int?) {
        guard let index else { return }
        engine?.selectAudioTrack(index: index)
    }

    public func selectSubtitle(_ index: Int?) {
        if let index { engine?.selectSubtitleTrack(index: index) } else { engine?.clearSubtitle() }
    }

    public func stop() {
        cancelCover()
        pip?.stopPictureInPicture()
        engine?.stop()
    }

    // MARK: Obraz v obraze

    public func startPiP() {
        guard let pip, pip.isPictureInPicturePossible else { return }
        pip.startPictureInPicture()
    }

    /// Softwarová cesta: vrstva se vzorky od enginu; nativní: AVPlayerLayer. Po každém přenačtení nový ovladač.
    func rebuildPiP() {
        guard let engine, !(engine.pictureInPictureActive) else { return }
        let controller: AVPictureInPictureController?
        let layer: AnyObject?
        if let source = engine.softwarePiPSource {
            layer = source.layer
            controller = layer === pipLayer ? pip : source.makePictureInPictureController()
        } else if let playerLayer = engine.nativePlayerLayer {
            layer = playerLayer
            controller = layer === pipLayer ? pip : AVPictureInPictureController(playerLayer: playerLayer)
        } else {
            layer = nil
            controller = nil
        }
        if controller !== pip {
            pip = controller
            controller?.delegate = self
            controller?.canStartPictureInPictureAutomaticallyFromInline = autoPiP
        }
        pipLayer = layer
        pipAvailable = controller != nil
    }
}

extension AetherHost: AVPictureInPictureControllerDelegate {
    public nonisolated func pictureInPictureControllerWillStartPictureInPicture(_ controller: AVPictureInPictureController) {
        MainActor.assumeIsolated {
            cancelCover()
            engine?.pictureInPictureActive = true
            // Titulky v okně PiP kreslí AVKit z WebVTT rendic (overlay aplikace tam vidět není).
            engine?.setNativeSubtitleRendering(true)
        }
    }

    public nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        MainActor.assumeIsolated {
            engine?.pictureInPictureActive = false
            engine?.setNativeSubtitleRendering(false)
            rebuildPiP()
            if restoring { finishCover() } else { cancelCover() }
            restoring = false
        }
    }

    public nonisolated func pictureInPictureController(_ controller: AVPictureInPictureController,
                                                failedToStartPictureInPictureWithError error: any Error) {
        MainActor.assumeIsolated {
            engine?.pictureInPictureActive = false
            engine?.setNativeSubtitleRendering(false)
        }
    }

    public nonisolated func pictureInPictureController(_ controller: AVPictureInPictureController,
                                                restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        MainActor.assumeIsolated {
            restoring = true
            startCover(then: completionHandler)
        }
    }
}

extension AetherHost {
    /// Plocha pro obraz enginu (AetherPlayerView z balíčku); engine sám přepíná vrstvu podle cesty.
    public func makeVideoView() -> UIView {
        let view = AetherPlayerView(frame: .zero)
        view.backgroundColor = .black
        engine?.bind(view: view)
        let container = AetherSurfaceView(video: view)
        surface = container
        rebuildPiP()
        return container
    }

    public func viewUpdated() { rebuildPiP() }
}

/// Sbírá řádky logu enginu od začátku načítání; když engine ohlásí zvolenou cestu
/// („dispatch: … → software/native“), vrátí řádky, které o ní rozhodly (pro diagnostiku).
public final class RouteLog: @unchecked Sendable {
    static let shared = RouteLog()
    private let lock = NSLock()
    private var lines: [String] = []
    private static let keywords = ["software", "routing", "route", "VideoToolbox", "forward-only", "seekable",
                                   "upscale", "processing", "interlace", "sequential", "hardware-decodable"]
    /// Celý log enginu posledního přehrávání (Nastavení → Diagnostika → Log AetherEngine).
    public static let fileURL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("aetherengine.log")
    private var file: FileHandle?
    private var written = 0

    /// Nový soubor logu pro další přehrávání.
    func restart() {
        lock.lock(); defer { lock.unlock() }
        try? file?.close()
        FileManager.default.createFile(atPath: Self.fileURL.path, contents: nil)
        file = try? FileHandle(forWritingTo: Self.fileURL)
        written = 0
        lines.removeAll()
    }

    func feed(_ line: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        if let file, written < 8_000_000, let data = (line + "\n").data(using: .utf8) {
            file.write(data)
            written += data.count
        }
        let text = line.replacingOccurrences(of: "[AetherEngine] ", with: "")
        if text.contains("dispatch: codec=") {
            let relevant = lines.filter { l in Self.keywords.contains { l.localizedCaseInsensitiveContains($0) } }
            lines.removeAll()
            let decision = text.contains("→ software") ? "software" : "systém (AVPlayer)"
            let why = relevant.suffix(3).map { String($0.prefix(160)) }
            return why.isEmpty
                ? "\(decision), engine důvod nenapsal (celý log: Nastavení → Diagnostika → Log AetherEngine)"
                : why.joined(separator: "\n")
        }
        lines.append(text)
        if lines.count > 80 { lines.removeFirst(lines.count - 80) }
        return nil
    }
}
