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
    private(set) var error: String?
    /// Právě hraje HDR obraz (PQ nebo HLG).
    private(set) var isHDR = false
    var subtitleError: String?

    /// Obraz v obraze; během něj hraje vlastní instance mpv.
    let pip = PiPController()
    /// Pozice i během obrazu v obraze.
    var currentTime: Double { pip.isActive ? pip.time : time }

    static let hdrKey = "hdrPassthrough"
    /// Displej umí HDR (EDR) a uživatel passthrough nevypnul.
    static var hdrEnabled: Bool {
        let wanted = UserDefaults.standard.object(forKey: hdrKey) as? Bool ?? true
        return wanted && UIScreen.main.potentialEDRHeadroom > 1
    }

    @ObservationIgnored private var core: MPVCore?
    @ObservationIgnored private var isStopped = false
    @ObservationIgnored private var pending: (url: URL, headers: [String: String], start: Double)?
    @ObservationIgnored private var layer: CAMetalLayer?
    @ObservationIgnored private var temporaryFiles: [URL] = []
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

    private func startIfReady() {
        guard core == nil, !isStopped, let layer, let pending else { return }
        let languages = Locale.preferredLanguages.compactMap { Locale(identifier: $0).language.languageCode?.identifier }
        core = MPVCore(output: .metal(layer, hdr: Self.hdrEnabled), url: pending.url, headers: pending.headers,
                       start: pending.start, languages: languages) { [weak self] in self?.handle($0) }
        if core == nil { error = "Přehrávač se nepodařilo spustit." }
    }

    private func handle(_ event: PlayerEvent) {
        guard !isStopped else { return }
        switch event {
        case .time(let value): time = value
        case .duration(let value): duration = value
        case .paused(let value): isPaused = value
        case .buffering(let value): isBuffering = value
        case .tracks(let value): tracks = value
        case .loaded: isLoaded = true
        case .ended: hasEnded = true
        case .failed(let message): error = message
        case .video(let width, let height, let gamma):
            isHDR = ["pq", "hlg"].contains(gamma)
            if !aspectNudged { videoSize = (width, height) }
        }
    }

    // MARK: Obraz v obraze

    func startPiP() {
        guard let pending, isLoaded, !pip.isActive else { return }
        var options = ["pause": "no"]
        if let audio = tracks.first(where: { $0.type == "audio" && $0.selected }) { options["aid"] = String(audio.id) }
        // Externí titulky se načtou ve stejném pořadí, takže čísla stop sedí.
        if !temporaryFiles.isEmpty { options["sub-files"] = temporaryFiles.map(\.path).joined(separator: ":") }
        options["sid"] = tracks.first(where: { $0.type == "sub" && $0.selected }).map { String($0.id) } ?? "no"
        let wasPaused = isPaused
        pip.onFinish = { [weak self] time, resume in self?.finishPiP(at: time, resume: resume) }
        core?.set("pause", "yes")
        setVideoEnabled(false)
        pip.start(url: pending.url, headers: pending.headers, at: time, options: options)
        if !pip.isActive {
            setVideoEnabled(true)
            if !wasPaused { core?.set("pause", "no") }
        }
    }

    func stopPiP() { pip.stop() }

    private func finishPiP(at position: Double, resume: Bool) {
        guard !isStopped else { return }
        time = position
        seek(to: position)
        setVideoEnabled(true)
        core?.set("pause", resume ? "no" : "yes")
    }

    func togglePause() { core?.set("pause", isPaused ? "no" : "yes") }
    func pause() { core?.set("pause", "yes") }
    func seek(to seconds: Double) { core?.command(["seek", String(seconds), "absolute"]) }
    func skip(_ seconds: Double) { core?.command(["seek", String(seconds), "relative"]) }
    func setSpeed(_ speed: Double) { core?.set("speed", String(speed)) }
    func selectAudio(_ id: Int) { core?.set("aid", String(id)) }
    func selectSubtitle(_ id: Int?) { core?.set("sid", id.map(String.init) ?? "no") }
    /// mpv si velikost vrstvy přečte jen při změně parametrů obrazu. Nepatrná změna poměru stran
    /// (o 0,01 %) ho k tomu donutí bez restartu dekodéru, takže obraz po otočení naskočí hned.
    func reconfigureVideo() {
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
    func setVideoEnabled(_ enabled: Bool) { core?.set("vid", enabled ? "auto" : "no") }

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
            core?.command(["sub-add", file.path, "select", subtitle.languageName, subtitle.lang])
            subtitleError = nil
        } catch {
            subtitleError = "Titulky se nepodařilo stáhnout: \(error.localizedDescription)"
        }
    }

    func stop() {
        isStopped = true
        if pip.isActive { pip.stop() }
        core?.shutdown()
        core = nil
        temporaryFiles.forEach { try? FileManager.default.removeItem(at: $0) }
    }
}
