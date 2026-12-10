import SwiftUI
import UIKit
import AVKit
import Combine
#if canImport(AetherEngine)
import AetherEngine
#endif

/// Třetí přehrávač v aplikaci (zkušební): AetherEngine. FFmpeg demux + VideoToolbox; MKV se za běhu
/// přebalí do HLS pro AVPlayer (nativní cesta), co AVPlayer neumí, dekóduje sám do vlastní vrstvy
/// (softwarová cesta). Na nativní cestě je obraz v obraze přímo AVKitu (AVPlayerLayer).
/// Jednodušší než přehrávač Fuze: stopy zvuku a titulků, titulky od doplňků, posun, PiP.
struct AetherPlayerScreen: View {
    let playback: Playback

    @Environment(\.dismiss) private var dismiss
    @Environment(\.closePlayer) private var closePlayer
    @Environment(\.scenePhase) private var scenePhase
    @Environment(AddonStore.self) private var addons
    @Environment(WatchStore.self) private var watch

    #if canImport(AetherEngine)
    @State private var host = AetherHost()
    #endif
    @State private var showControls = true
    @State private var interaction = 0
    @State private var scrub: Double?

    private var context: PlaybackContext { playback.context }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            #if canImport(AetherEngine)
            if let engine = host.engine {
                AetherVideoContainer(engine: engine, host: host).ignoresSafeArea()
            }
            subtitleOverlay
            if host.isBuffering && host.error == nil {
                ProgressView().controlSize(.large).tint(.white)
            }
            if let error = host.error {
                Text(error).foregroundStyle(.white).multilineTextAlignment(.center).padding()
            }
            Color.clear.contentShape(Rectangle())
                .onTapGesture {
                    withAnimation(.easeInOut(duration: 0.2)) { showControls.toggle() }
                    interaction += 1
                }
            if showControls { controls.transition(.opacity) }
            #else
            VStack(spacing: 16) {
                Text("Přehrávač AetherEngine není v tomto sestavení k dispozici.").foregroundStyle(.white)
                Button("Zavřít", action: close).buttonStyle(.glass)
            }
            #endif
        }
        .statusBarHidden(!showControls)
        .persistentSystemOverlays(.hidden)
        #if canImport(AetherEngine)
        .task {
            let url: URL
            do { url = try await StreamResolver.resolve(playback.url) } catch {
                host.error = error.localizedDescription
                return
            }
            await host.load(url: url, headers: playback.headers, start: watch.position(for: context))
            var subtitles = playback.subtitles
            if context.item.type != WebDAVFile.type {
                subtitles += await addons.subtitles(type: context.item.type, id: context.videoID)
            }
            host.addSubtitles(subtitles)
        }
        .task(id: interaction) {
            try? await Task.sleep(for: .seconds(5))
            if !Task.isCancelled && host.isPlaying && scrub == nil { withAnimation { showControls = false } }
        }
        .onChange(of: Int(host.time / 5)) { saveProgress() }
        .onChange(of: host.hasEnded) {
            guard host.hasEnded else { return }
            watch.markWatched(context)
            close()
        }
        .onChange(of: scenePhase) {
            if scenePhase == .background { saveProgress() }
        }
        .onDisappear {
            saveProgress()
            host.stop()
        }
        #endif
    }

    #if canImport(AetherEngine)
    /// Titulky kreslí aplikace (engine dává jen texty a obrázky s časy).
    @ViewBuilder
    private var subtitleOverlay: some View {
        if let image = host.cueImage {
            Image(decorative: image, scale: 1).resizable().scaledToFit()
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                .padding(.bottom, 24)
                .allowsHitTesting(false)
        } else if !host.cueText.isEmpty {
            VStack {
                Spacer()
                Text(host.cueText)
                    .font(.system(size: 22, weight: .semibold))
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.9), radius: 3)
                    .padding(.horizontal, 40)
                    .padding(.bottom, showControls ? 90 : 30)
            }
            .allowsHitTesting(false)
        }
    }

    private var controls: some View {
        ZStack {
            LinearGradient(colors: [.black.opacity(0.6), .clear, .clear, .black.opacity(0.7)],
                           startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
                .allowsHitTesting(false)
            VStack {
                topBar
                Spacer()
                bottomBar
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            centerButtons
        }
        .foregroundStyle(.white)
    }

    private var topBar: some View {
        HStack(spacing: 12) {
            Button(action: close) {
                Image(systemName: "xmark").font(.title3.weight(.semibold)).frame(width: 44, height: 44)
            }
            .buttonStyle(.glass)
            VStack(alignment: .leading, spacing: 2) {
                Text(context.title).font(.headline).lineLimit(1)
                Text("AetherEngine · \(host.routeName)").font(.caption).foregroundStyle(.white.opacity(0.7))
            }
            Spacer()
            if host.pipAvailable {
                Button { host.startPiP() } label: {
                    Image(systemName: "pip.enter").font(.title3).frame(width: 44, height: 44)
                }
                .buttonStyle(.glass)
            }
            trackMenu(title: "Zvuk", icon: "waveform", tracks: host.audioTracks, selected: host.activeAudio,
                      allowOff: false) { host.selectAudio($0) }
            trackMenu(title: "Titulky", icon: "captions.bubble", tracks: host.subtitleTracks, selected: host.activeSubtitle,
                      allowOff: true) { host.selectSubtitle($0) }
        }
    }

    private func trackMenu(title: String, icon: String, tracks: [AetherHost.Track], selected: Int?, allowOff: Bool,
                           select: @escaping (Int?) -> Void) -> some View {
        Menu {
            Section(title) {
                if allowOff {
                    Button { select(nil) } label: {
                        if selected == nil { Label("Vypnuto", systemImage: "checkmark") } else { Text("Vypnuto") }
                    }
                }
                ForEach(tracks) { track in
                    Button { select(track.id) } label: {
                        if track.id == selected { Label(track.name, systemImage: "checkmark") } else { Text(track.name) }
                    }
                }
            }
        } label: {
            Image(systemName: icon).font(.title3).frame(width: 44, height: 44)
        }
        .buttonStyle(.glass)
        .disabled(tracks.isEmpty)
        .simultaneousGesture(TapGesture().onEnded { interaction += 1 })
    }

    private var centerButtons: some View {
        HStack(spacing: 48) {
            Button { host.skip(-10); interaction += 1 } label: {
                Image(systemName: "gobackward.10").font(.system(size: 30)).frame(width: 64, height: 64)
            }
            Button { host.togglePause(); interaction += 1 } label: {
                Image(systemName: host.isPlaying ? "pause.fill" : "play.fill").font(.system(size: 38)).frame(width: 80, height: 80)
            }
            Button { host.skip(10); interaction += 1 } label: {
                Image(systemName: "goforward.10").font(.system(size: 30)).frame(width: 64, height: 64)
            }
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.circle)
    }

    private var bottomBar: some View {
        HStack(spacing: 12) {
            Text(format(scrub ?? host.time)).font(.footnote.monospacedDigit())
            Slider(value: Binding(get: { scrub ?? host.time }, set: { scrub = $0 }),
                   in: 0...max(host.duration, 1)) { editing in
                if !editing, let target = scrub {
                    host.seek(to: target)
                    scrub = nil
                }
                interaction += 1
            }
            Text(format(host.duration)).font(.footnote.monospacedDigit())
        }
    }

    private func saveProgress() {
        guard host.duration > 0, host.time > 0, !host.hasEnded else { return }
        watch.update(context, position: host.time, duration: host.duration)
    }
    #endif

    private func close() {
        let landscape = UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.effectiveGeometry.interfaceOrientation }
            .contains { $0.isLandscape }
        OrientationLock.set(.portrait)
        let finish = { if let closePlayer { closePlayer() } else { dismiss() } }
        guard landscape else { return finish() }
        Task {
            try? await Task.sleep(for: .milliseconds(450))
            finish()
        }
    }

    private func format(_ seconds: Double) -> String {
        let total = Int(max(seconds, 0))
        return Duration.seconds(total).formatted(.time(pattern: total >= 3600 ? .hourMinuteSecond : .minuteSecond))
    }
}

#if canImport(AetherEngine)

/// Obal AetherEngine pro SwiftUI: stav z jeho Combine publisherů, ovládání a obraz v obraze.
@MainActor @Observable
final class AetherHost: NSObject {
    struct Track: Identifiable {
        let id: Int
        let name: String
    }

    var time = 0.0
    var duration = 0.0
    var isPlaying = false
    var isBuffering = true
    var hasEnded = false
    var error: String?
    var audioTracks: [Track] = []
    var subtitleTracks: [Track] = []
    var activeAudio: Int?
    var activeSubtitle: Int?
    var cueText = ""
    var cueImage: CGImage?
    var pipAvailable = false
    var routeName = "…"

    @ObservationIgnored let engine: AetherEngine?
    @ObservationIgnored private var cancellables: Set<AnyCancellable> = []
    @ObservationIgnored private var cues: [SubtitleCue] = []
    @ObservationIgnored private var pip: AVPictureInPictureController?
    @ObservationIgnored private var pipLayer: AnyObject?
    @ObservationIgnored private var addedSubtitles = Set<String>()

    override init() {
        let engine = try? AetherEngine()
        self.engine = engine
        super.init()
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
        engine.$subtitleCues.sink { [weak self] in
            self?.cues = $0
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
        var name = info.name.isEmpty ? (info.language ?? "Stopa \(info.id)") : info.name
        if let language = info.language, !info.name.isEmpty, !name.localizedCaseInsensitiveContains(language) {
            name += " (\(language))"
        }
        if info.channels > 0 { name += " · \(info.channels) ch" }
        if info.isAtmos { name += " · Atmos" }
        return Track(id: info.id, name: name)
    }

    private func apply(_ state: PlaybackState) {
        isPlaying = state == .playing
        if state == .ended { hasEnded = true }
        if case .error(let message) = state { error = message }
        if state == .playing || state == .paused { isBuffering = engine?.isBuffering ?? false }
        pip?.invalidatePlaybackState()
    }

    private func updateCue(at time: Double) {
        let active = cues.filter { $0.startTime <= time && time < $0.endTime }
        var lines: [String] = []
        var image: CGImage?
        for cue in active {
            switch cue.body {
            case .text(let text): lines.append(text)
            case .richText(let runs): lines.append(runs.map(\.text).joined())
            case .image(let picture): image = picture.cgImage
            }
        }
        let text = lines.joined(separator: "\n")
        if text != cueText { cueText = text }
        if image !== cueImage { cueImage = image }
    }

    func load(url: URL, headers: [String: String], start: Double?) async {
        guard let engine else { return }
        do {
            try await engine.load(url: url, startPosition: (start ?? 0) > 5 ? start : nil,
                                  options: LoadOptions(httpHeaders: headers))
            engine.play()
        } catch is CancellationError {
        } catch {
            self.error = "Video nejde přehrát: \(error.localizedDescription)"
        }
    }

    /// Titulky od doplňků; hlavičky streamu se jim neposílají (jiný server).
    func addSubtitles(_ items: [SubtitleItem]) {
        guard let engine else { return }
        for item in items where !addedSubtitles.contains(item.url) {
            guard let url = URL(string: item.url), ["http", "https"].contains(url.scheme?.lowercased()) else { continue }
            addedSubtitles.insert(item.url)
            _ = engine.addExternalSubtitleTrack(ExternalSubtitleTrack(url: url, name: item.languageName, language: item.lang,
                                                                       httpHeaders: [:]))
        }
    }

    func togglePause() {
        guard let engine else { return }
        engine.state == .playing ? engine.pause() : engine.play()
    }

    func skip(_ seconds: Double) { seek(to: max(time + seconds, 0)) }

    func seek(to seconds: Double) {
        guard let engine else { return }
        time = seconds
        Task { await engine.seek(to: seconds) }
    }

    func selectAudio(_ index: Int?) {
        guard let index else { return }
        engine?.selectAudioTrack(index: index)
    }

    func selectSubtitle(_ index: Int?) {
        if let index { engine?.selectSubtitleTrack(index: index) } else { engine?.clearSubtitle() }
    }

    func stop() {
        pip?.stopPictureInPicture()
        engine?.stop()
    }

    // MARK: Obraz v obraze

    func startPiP() {
        guard let pip, pip.isPictureInPicturePossible else { return }
        pip.startPictureInPicture()
    }

    /// Softwarová cesta: vrstva se vzorky od enginu; nativní: AVPlayerLayer. Po každém přenačtení nový ovladač.
    fileprivate func rebuildPiP() {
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
            controller?.canStartPictureInPictureAutomaticallyFromInline = PlaybackPreferences.autoPiP
        }
        pipLayer = layer
        pipAvailable = controller != nil
    }
}

extension AetherHost: AVPictureInPictureControllerDelegate {
    nonisolated func pictureInPictureControllerWillStartPictureInPicture(_ controller: AVPictureInPictureController) {
        MainActor.assumeIsolated { engine?.pictureInPictureActive = true }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        MainActor.assumeIsolated {
            engine?.pictureInPictureActive = false
            rebuildPiP()
        }
    }

    nonisolated func pictureInPictureController(_ controller: AVPictureInPictureController,
                                                failedToStartPictureInPictureWithError error: any Error) {
        MainActor.assumeIsolated { engine?.pictureInPictureActive = false }
    }

    nonisolated func pictureInPictureController(_ controller: AVPictureInPictureController,
                                                restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        completionHandler(true)
    }
}

/// Plocha pro obraz enginu (AetherPlayerView z balíčku); engine sám přepíná vrstvu podle cesty.
private struct AetherVideoContainer: UIViewRepresentable {
    let engine: AetherEngine
    let host: AetherHost

    func makeUIView(context: Context) -> AetherPlayerView {
        let view = AetherPlayerView(frame: .zero)
        view.backgroundColor = .black
        engine.bind(view: view)
        return view
    }

    func updateUIView(_ uiView: AetherPlayerView, context: Context) {
        host.rebuildPiP()
    }
}

#endif
