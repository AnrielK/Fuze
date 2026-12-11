import Foundation
import Observation
import QuartzCore
import UIKit

@MainActor
@Observable
final class MPVPlayer {
    private(set) var time: Double = 0
    private(set) var duration: Double = 0
    private(set) var isPaused = false
    private(set) var isBuffering = false
    private(set) var isLoaded = false
    private(set) var hasEnded = false
    private(set) var tracks: [Track] = []
    var error: String?
    /// Právě hraje HDR obraz (PQ nebo HLG).
    private(set) var isHDR = false
    var subtitleError: String?

    /// Obraz v obraze; během něj hraje vlastní instance mpv.
    let pip = PiPController()
    /// Pozice (dřív se lišila během obrazu v obraze).
    var currentTime: Double { time }

    static let hdrKey = "hdrPassthrough"
    /// Displej umí HDR (EDR) a uživatel passthrough nevypnul.
    static var hdrEnabled: Bool {
        let wanted = UserDefaults.standard.object(forKey: hdrKey) as? Bool ?? true
        return wanted && UIScreen.main.potentialEDRHeadroom > 1
    }

    @ObservationIgnored private var core: MPVCore? {
        didSet { cacheAccess.core = core }
    }
    /// Přístup k mezipaměti mpv z pozadí (rozpoznání hlasu čte zvuk úseků titulků z ní).
    nonisolated let cacheAccess = CacheAccess()

    final class CacheAccess: @unchecked Sendable {
        private let lock = NSLock()
        private weak var _core: MPVCore?
        var core: MPVCore? {
            get { lock.withLock { _core } }
            set { lock.withLock { _core = newValue } }
        }

        func dump(from start: Double, to end: Double, path: String) -> String? {
            guard let core else { return "přehrávač neběží" }
            return core.dumpCache(from: start, to: end, path: path)
        }

        func cacheEnd() -> Double? { core?.cacheEnd() }

        /// Aktuální snímek videa (kryt při návratu z PiP u výstupu AVFoundation).
        func screenshot() -> CGImage? { core?.screenshot() }
    }

    /// Aktuální snímek videa; mpv ho připraví mimo hlavní vlákno.
    func snapshot() async -> UIImage? {
        let access = cacheAccess
        let image = await Task.detached(priority: .userInitiated) { access.screenshot() }.value
        return image.map { UIImage(cgImage: $0) }
    }
    @ObservationIgnored private var isStopped = false
    @ObservationIgnored private var pending: (url: URL, headers: [String: String], start: Double)?
    @ObservationIgnored private var layer: CAMetalLayer?
    @ObservationIgnored private var temporaryFiles: [URL] = []
    /// Titulky přidané přes `sub-add` (soubor, název, jazyk), aby se daly vrátit po obnově souboru.
    @ObservationIgnored private var addedSubtitles: [(path: String, title: String, lang: String)] = []
    /// Soubor je na pozadí zavřený (síť uvolněná); co obnovit po návratu.
    @ObservationIgnored private var suspended: (time: Double, aid: Int?, sid: Int?, sidFile: String?)?
    /// Obnova čeká na načtení souboru, pak se vrátí titulky a stopy.
    @ObservationIgnored private var restoreAfterLoad: (aid: Int?, sid: Int?, sidFile: String?)?
    @ObservationIgnored private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    @ObservationIgnored private var suspendTimer: Task<Void, Never>?
    @ObservationIgnored private var videoSize = (width: 0, height: 0)
    @ObservationIgnored private var aspectNudged = false

    func load(url: URL, headers: [String: String], start: Double) {
        pending = (url, headers, start)
        startIfReady()
    }

    func attach(_ layer: CAMetalLayer) {
        self.layer = layer
        startIfReady()
    }

    /// Jazyky, vzhled titulků; při překladu se vlastní titulky mpv schovají.
    private var playerOptions: [String: String] {
        var options = PlaybackPreferences.mpvOptions
        if translating {
            options["sub-visibility"] = "no"
            // mpv dostává titulky o kus dřív, než se mají ukázat, aby byl překlad hotový včas.
            options["sub-delay"] = String(-Self.translationLookahead)
        }
        return options
    }

    /// Titulky se překládají na zařízení a kreslí v aplikaci.
    /// Zapnuté v Nastavení, nebo kvůli anglickým titulkům z OpenSubtitles (přeloží je offline model).
    let translating = PlaybackPreferences.translationActive
    /// Řádek titulků s časem, kdy se má ukázat (jen při překladu).
    typealias TimedLine = SubtitleCue

    /// O kolik sekund dřív se titulky čtou, aby se stihly přeložit.
    static let translationLookahead = 8.0
    /// Nadcházející a aktuální řádky titulků.
    private(set) var subtitleLines: [TimedLine] = []

    /// Řádek, který se má právě ukázat.
    var currentLine: TimedLine? {
        subtitleLines.last { $0.start <= time && time < $0.end }
    }

    private func startIfReady() {
        guard core == nil, !isStopped, let layer, let pending else { return }
        pip.player = self
        hwdecMode = "videotoolbox"
        // Výstup AVFoundation: mpv kreslí rovnou do vrstvy PiP, Metal vrstva zůstává jen jako spouštěč.
        let output: VideoOutput
        if PlaybackPreferences.avfoundationOutput {
            pip.enterDirectMode(hdr: Self.hdrEnabled)
            output = .avfoundation(pip.layer)
        } else {
            output = .metal(layer, hdr: Self.hdrEnabled, pip: PiPController.isSupported ? pip.renderer : nil)
        }
        core = MPVCore(output: output,
                       url: pending.url, headers: pending.headers,
                       start: pending.start, languages: [], extra: playerOptions) { [weak self] in self?.handle($0) }
        if core == nil { error = "Přehrávač se nepodařilo spustit." }
    }

    private func handle(_ event: PlayerEvent) {
        guard !isStopped else { return }
        switch event {
        case .time(let value):
            let jumped = abs(value - time) > 2
            time = value
            if jumped {
                pip.playbackChanged()
                // Po přeskoku řádky z jiného místa neplatí.
                subtitleLines.removeAll { $0.end < value - 1 || $0.start > value + Self.translationLookahead + 10 }
            }
        case .duration(let value):
            duration = value
            pip.playbackChanged()
        case .paused(let value):
            isPaused = value
            pip.playbackChanged(paused: value)
        case .buffering(let value): isBuffering = value
        case .tracks(let value): tracks = value
        case .loaded:
            isLoaded = true
            restoreTracksIfNeeded()
            pip.playbackChanged(paused: isPaused)
            // Nastavení → Přehrávač → Obraz v obraze z paměti (u výstupu AVFoundation zbytečné).
            if !pip.direct, PlaybackPreferences.pipFromMemory, core?.supportsSoftwareOutput == true { pip.enterInlineMode() }
        case .ended: hasEnded = true
        case .failed(let message): error = message
        case .subtitle(let raw, let start, let end):
            // Stejná úprava jako u souboru titulků, aby se našel předpřeklad.
            let text = SubtitleText.normalize(raw)
            guard !text.isEmpty else { break }
            let lookahead = Self.translationLookahead
            // Začátek podle okamžiku, kdy mpv řádek ukázal; z časů mpv se bere jen délka,
            // ta nezávisí na tom, jestli v nich je posun `sub-delay` započtený.
            let begin = time + lookahead
            let length = start.flatMap { s in end.map { $0 - s } } ?? 4
            let finish = begin + min(max(length, 0.5), 15)
            subtitleLines.removeAll { $0.end < time - 1 || $0.start >= begin }
            subtitleLines.append(TimedLine(text: text, start: begin, end: finish))
        case .restarted:
            pip.outputRestored()
        case .video(let width, let height, let gamma):
            isHDR = ["pq", "hlg"].contains(gamma)
            if !aspectNudged { videoSize = (width, height) }
            pip.setVideoSize(width: width, height: height)
        }
    }

    // MARK: Obraz v obraze

    func startPiP(automatic: Bool = false) {
        guard isLoaded, !pip.isActive else { return }
        guard pip.direct || core?.supportsSoftwareOutput == true else {
            pip.message = "Obraz v obraze: kreslení do paměti se nepodařilo připravit."
            return
        }
        pip.start(automatic: automatic)
    }

    func stopPiP() { pip.stop() }

    /// Přepnutí výstupu za běhu; dekodér i stream zůstanou, takže se nic znovu nenačítá.
    /// Továrna na novou Metal vrstvu (po pozadí se na starou výstup znovu nenahodí).
    @ObservationIgnored var layerFactory: (() -> CAMetalLayer)?
    @ObservationIgnored private var outputGeneration = 0

    /// Stejně jako v iOS-SCC: výstup se mění za chodu, soubor zůstane otevřený a data v paměti.
    func setOutput(software: Bool, maxWidth: Int = 960) {
        // Výstup AVFoundation se nepřepíná, PiP bere snímky přímo z něj.
        guard let core, !pip.direct else { return }
        outputGeneration += 1
        if software {
            // Zmenšení na grafice (scale_vt) bez změny dekodéru: změna hwdec znamená nový dekodér
            // a přetočení na klíčový snímek, a to bylo při přechodu do PiP a zpět nejpomalejší.
            // mpv pak malé snímky samo stáhne do paměti. Když scale_vt nejde, postaru: dekodér
            // kopíruje do paměti a zmenšuje procesor.
            if scaleVTWorks != false, let filter = vtScaleFilter(maxWidth: maxWidth),
               (isHDR && core.setNow("vf", filter + Self.sdrColors)) || core.setNow("vf", filter) {
                setHwdec("videotoolbox")
                watchVTScale(generation: outputGeneration, maxWidth: maxWidth)
            } else {
                setHwdec("videotoolbox-copy")
                core.set("vf", "scale=w=\(maxWidth):h=-2")
            }
            core.set("sw-fast", "yes")
            core.set("vo", "libmpv")
        } else {
            if let fresh = layerFactory?() {
                layer = fresh
                core.setLayer(fresh)
            }
            core.set("vf", "")
            setHwdec("videotoolbox")
            core.set("vo", "gpu-next")
            verifyMetalOutput(generation: outputGeneration)
        }
    }

    @ObservationIgnored private var hwdecMode = "videotoolbox"
    /// Funguje zmenšení snímků na grafice (scale_vt)? nil = ještě se nezkoušelo.
    @ObservationIgnored private var scaleVTWorks: Bool?

    /// hwdec jen při skutečné změně (každá změna = nový dekodér a přetočení).
    private func setHwdec(_ mode: String) {
        guard mode != hwdecMode else { return }
        hwdecMode = mode
        core?.set("hwdec", mode)
    }

    /// HDR → SDR převodem ve VideoToolboxu (s mapováním tónů od Applu): okno PiP dostává 8bitové
    /// snímky a bez převodu by HDR vypadalo vybledle a jinak než na celé obrazovce.
    private static let sdrColors = ":color_matrix=bt709:color_primaries=bt709:color_transfer=bt709"

    private func vtScaleFilter(maxWidth: Int) -> String? {
        guard videoSize.width > 0, videoSize.height > 0 else { return nil }
        let width = min(maxWidth, videoSize.width) & ~1
        let height = max(Int(Double(width) * Double(videoSize.height) / Double(videoSize.width)) & ~1, 2)
        return "scale_vt=w=\(width):h=\(height)"
    }

    /// Když přes scale_vt do 2,5 s nepřijde žádný snímek, přepne se na kopírování do paměti.
    private func watchVTScale(generation: Int, maxWidth: Int) {
        let before = pip.renderer.frameCount
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(2500))
            guard let self, self.outputGeneration == generation, !self.isPaused,
                  self.pip.renderer.frameCount == before, self.scaleVTWorks != true else {
                if let self, self.outputGeneration == generation, self.pip.renderer.frameCount > before {
                    self.scaleVTWorks = true
                }
                return
            }
            self.scaleVTWorks = false
            self.setOutput(software: true, maxWidth: maxWidth)
        }
    }

    /// Metal výstup běží a má nakonfigurovaný obraz.
    var metalOutputRunning: Bool {
        guard let core else { return false }
        return core.string("current-vo") == "gpu-next" && core.string("vo-configured") == "yes"
    }

    /// Když se Metal do chvíle nerozjede, obnoví se obrazová stopa (pomalejší, ale spolehlivé).
    private func verifyMetalOutput(generation: Int) {
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(2500))
            guard let self, let core = self.core, self.outputGeneration == generation, !self.pip.isActive,
                  !self.pip.inlineMode else { return }
            let running = core.string("current-vo") == "gpu-next" && core.string("vo-configured") == "yes"
            if running || self.isPaused { return }
            self.setVideoEnabled(false)
            self.setVideoEnabled(true)
        }
    }

    func togglePause() { core?.set("pause", isPaused ? "no" : "yes") }
    func pause() { core?.set("pause", "yes") }
    func play() { core?.set("pause", "no") }
    func seek(to seconds: Double) { core?.command(["seek", String(seconds), "absolute"]) }
    func skip(_ seconds: Double) { core?.command(["seek", String(seconds), "relative"]) }
    /// Nastavená rychlost přehrávání (pro zaškrtnutí v panelu).
    private(set) var speed = 1.0
    func setSpeed(_ speed: Double) {
        self.speed = speed
        core?.set("speed", String(speed))
        // Průchod Dolby (Atmos) hraje jen rychlostí 1×.
        if PlaybackPreferences.audioPassthrough { core?.setPassthrough(abs(speed - 1) < 0.001) }
    }

    /// Po změně rozměru vrstvy videa ať mpv znovu rozvrhne vrstvu titulků (plátno i rám).
    /// Bez toho mohla zůstat podle dřívější velikosti (otočení, start na výšku) a druhý řádek
    /// titulků vyjel pod displej. Obě hodnoty znamenají plné rozlišení displeje.
    @ObservationIgnored private var osdToggle = false
    func refreshSubtitleLayout() {
        guard pip.direct, let core else { return }
        osdToggle.toggle()
        core.set("avfoundation-osd-max-height", osdToggle ? "4320" : "0")
    }

    /// Titulky v okně PiP: jen během PiP (a se zapnutým nastavením) se skládají do snímku,
    /// rozvržené v rozměru snímku, aby okno neměnilo velikost s každým titulkem.
    func setPiPSubtitles(_ active: Bool) {
        guard pip.direct, let core else { return }
        core.set("avfoundation-pip-composite-osd", active && PlaybackPreferences.pipSubtitles ? "yes" : "no")
    }

    /// Co se právě přehrává a jak (pro diagnostiku): HDR / Dolby Vision, dekodér, zvuk a průchod.
    func formatDiagnostics() -> String {
        guard let core else { return "" }
        func get(_ name: String) -> String? { core.string(name).flatMap { $0.isEmpty ? nil : $0 } }
        var video = [get("video-codec-name") ?? get("video-format") ?? "?"]
        if let w = get("video-params/w"), let h = get("video-params/h") { video.append("\(w)×\(h)") }
        if let gamma = get("video-params/gamma") {
            video.append(["pq": "HDR10 (PQ)", "hlg": "HLG"][gamma] ?? gamma)
        }
        if let profile = get("current-tracks/video/dolby-vision-profile") {
            video.append("Dolby Vision P\(profile)" + (get("current-tracks/video/dolby-vision-level").map { " L\($0)" } ?? ""))
        }
        var audio = [get("current-tracks/audio/codec") ?? "?"]
        if let channels = get("current-tracks/audio/demux-channel-count") { audio.append("\(channels) k.") }
        let format = get("audio-params/format") ?? ""
        audio.append(format.hasPrefix("spdif") ? "průchod do systému (\(format))" : "dekóduje mpv")
        if let ao = get("current-ao") { audio.append("výstup \(ao)") }
        let subtitles = translating ? "kreslí aplikace (překlad)"
            : (get("sub-text") == nil && get("current-tracks/sub/id") == nil ? "vypnuté"
               : "kreslí mpv" + (pip.direct ? (get("avfoundation-pip-composite-osd") == "yes" ? ", do obrazu (PiP)" : ", vlastní vrstva") : ""))
        let dropped = "zahozené snímky: \(get("frame-drop-count") ?? "0") na výstupu, \(get("decoder-frame-drop-count") ?? "0") v dekodéru"
        return "titulky: \(subtitles) · \(dropped)\n"
            + "obraz: " + video.joined(separator: " · ") + " · dekodér \(get("hwdec-current") ?? "sw")"
            + "\nzvuk: " + audio.joined(separator: " · ")
    }
    func selectAudio(_ id: Int) { core?.set("aid", String(id)) }
    func selectSubtitle(_ id: Int?) { core?.set("sid", id.map(String.init) ?? "no") }
    /// mpv si velikost vrstvy přečte jen při změně parametrů obrazu. Nepatrná změna poměru stran
    /// (o 0,01 %) ho k tomu donutí bez restartu dekodéru, takže obraz po otočení naskočí hned.
    func reconfigureVideo() {
        // AVSampleBufferDisplayLayer se přizpůsobí sama; nové nastavení obrazu by ji jen vyprázdnilo (bliknutí).
        if pip.direct { return }
        guard videoSize.width > 0, videoSize.height > 0 else {
            setVideoEnabled(false)
            setVideoEnabled(true)
            return
        }
        aspectNudged.toggle()
        let aspect = Double(videoSize.width) / Double(videoSize.height) * 1.0001
        core?.set("video-aspect-override", aspectNudged ? String(format: "%.6f", aspect) : "no")
    }

    /// Na pozadí se vypíná obraz, jinak po návratu zůstane černá obrazovka.
    func setVideoEnabled(_ enabled: Bool) {
        // VideoToolbox a AVSampleBufferDisplayLayer smí běžet i na pozadí (okno PiP), obraz se nevypíná.
        // Jen když iOS na pozadí dekodér zabil (vrstva hlásí chybu), obrazová stopa se obnoví.
        if pip.direct {
            guard enabled, pip.layer.sampleBufferRenderer.status == .failed else { return }
            pip.layer.sampleBufferRenderer.flush()
            core?.set("vid", "no")
            core?.set("vid", "auto")
            return
        }
        core?.set("vid", enabled ? "auto" : "no")
    }

    /// Titulky se stahují zvlášť, aby se hlavičky streamu neposílaly na cizí server.
    func addSubtitle(_ subtitle: SubtitleItem) async {
        guard let url = URL(string: subtitle.url), ["http", "https"].contains(url.scheme?.lowercased()) else {
            subtitleError = "Neplatná adresa titulků."
            return
        }
        do {
            var request = URLRequest(url: url)
            subtitle.headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
            let (data, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                throw AddonError.badStatus(http.statusCode)
            }
            let ext = ["srt", "vtt", "ass", "ssa"].contains(url.pathExtension.lowercased()) ? url.pathExtension : "srt"
            let file = URL.temporaryDirectory.appending(path: "\(UUID().uuidString).\(ext)")
            try data.write(to: file)
            guard !isStopped else {
                try? FileManager.default.removeItem(at: file)
                return
            }
            temporaryFiles.append(file)
            addSubtitleFile(file, title: subtitle.languageName, lang: subtitle.lang)
        } catch {
            subtitleError = "Titulky se nepodařilo stáhnout: \(error.localizedDescription)"
        }
    }

    /// Místní soubor titulků (např. z OpenSubtitles); soubor se nemaže, patří schránce.
    func addSubtitleFile(_ file: URL, title: String, lang: String, select: Bool = true) {
        guard !isStopped else { return }
        // Už přidaný soubor se jen vybere (žádná dvojitá stopa).
        if let track = tracks.first(where: { $0.externalFile == file.path }) {
            if select { selectSubtitle(track.id) }
            return
        }
        addedSubtitles.append((file.path, title, lang))
        core?.command(["sub-add", file.path, select ? "select" : "auto", title, lang])
        subtitleError = nil
    }

    // MARK: Úseky (úvod, titulky)

    /// Kapitoly souboru (název, začátek v sekundách).
    func chapters() -> [(title: String, time: Double)] {
        guard let core, let count = core.string("chapter-list/count").flatMap(Int.init), count > 0 else { return [] }
        return (0..<min(count, 200)).compactMap { index in
            guard let time = core.string("chapter-list/\(index)/time").flatMap(Double.init) else { return nil }
            return (core.string("chapter-list/\(index)/title") ?? "", time)
        }
    }

    /// Řádky vybraných (jinak prvních přidaných) externích titulků; vložené stopy číst nejde.
    func externalSubtitleCues() -> [SubtitleCue] {
        let selected = tracks.first { $0.type == "sub" && $0.selected && $0.externalFile != nil }?.externalFile
        guard let path = selected ?? addedSubtitles.first?.path,
              let data = FileManager.default.contents(atPath: path) else { return [] }
        return SubtitleFile.parse(data, fileExtension: (path as NSString).pathExtension)
    }

    // MARK: Pozadí

    /// Jak dlouho smí pozastavený soubor na pozadí držet spojení, než se zavře.
    static let backgroundGrace: Duration = .seconds(20)

    /// Pozastavené mpv drží spojení otevřené a hostingy (Webshare) ho počítají jako
    /// běžící stahování, i když je appka uspaná. Po krátké chvíli na pozadí se proto
    /// soubor zavře (jádro, vrstva i nastavení zůstanou) a po návratu se načte znovu
    /// od stejného místa se stejnými stopami a titulky.
    func enterBackground() {
        guard core != nil, isLoaded, !hasEnded, suspended == nil, !pip.isActive else { return }
        suspendTimer?.cancel()
        // Krátký čas na pozadí, aby se spojení stihlo zavřít dřív, než iOS appku uspí.
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "mpv-suspend") { [weak self] in
            MainActor.assumeIsolated { self?.suspendNow() }
        }
        suspendTimer = Task { [weak self] in
            try? await Task.sleep(for: Self.backgroundGrace)
            guard !Task.isCancelled else { return }
            self?.suspendNow()
        }
    }

    /// Návrat do popředí: zruší čekání, nebo znovu otevře zavřený soubor.
    func enterForeground() {
        suspendTimer?.cancel()
        suspendTimer = nil
        endBackgroundTask()
        guard let saved = suspended, let core, !isStopped else { return }
        suspended = nil
        restoreAfterLoad = (saved.aid, saved.sid, saved.sidFile)
        // Volby platí pro další načtený soubor; pauza i hlavičky zůstávají z původního.
        core.set("start", String(format: "%.3f", saved.time))
        core.command(["loadfile", pendingURL ?? "", "replace"])
    }

    private var pendingURL: String? { pending?.url.absoluteString }

    private func suspendNow() {
        defer { endBackgroundTask() }
        suspendTimer = nil
        guard let core, suspended == nil, !isStopped, !pip.isActive, pendingURL != nil else { return }
        let sub = tracks.first { $0.type == "sub" && $0.selected }
        suspended = (time, tracks.first { $0.type == "audio" && $0.selected }?.id, sub?.id, sub?.externalFile)
        // `stop` zavře soubor i síť; END_FILE s důvodem stop se jako konec přehrávání nehlásí.
        core.command(["stop"])
    }

    private func restoreTracksIfNeeded() {
        guard let restore = restoreAfterLoad, let core else { return }
        restoreAfterLoad = nil
        core.set("start", "none")
        // Externí titulky patří k souboru, po znovunačtení se musí přidat znovu (nové ID).
        for added in addedSubtitles where FileManager.default.fileExists(atPath: added.path) {
            let select = added.path == restore.sidFile
            core.command(["sub-add", added.path, select ? "select" : "auto", added.title, added.lang])
        }
        if let aid = restore.aid { core.set("aid", String(aid)) }
        if restore.sidFile == nil {
            core.set("sid", restore.sid.map(String.init) ?? "no")
        }
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    func stop() {
        suspendTimer?.cancel()
        endBackgroundTask()
        isStopped = true
        if pip.isActive { pip.stop() }
        core?.shutdown()
        core = nil
        temporaryFiles.forEach { try? FileManager.default.removeItem(at: $0) }
    }
}
