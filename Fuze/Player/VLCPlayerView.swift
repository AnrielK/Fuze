import SwiftUI
import UIKit
#if canImport(VLCKit)
import VLCKit
#endif

/// Druhý přehrávač v aplikaci: VLC (VLCKit 4) s vlastním obrazem v obraze.
/// Jednodušší než přehrávač Fuze (mpv): stopy zvuku a titulků, titulky od doplňků, posun, PiP.
/// Rozkoukané se ukládá stejně jako u přehrávače Fuze.
struct VLCPlayerView: View {
    let playback: Playback

    @Environment(\.dismiss) private var dismiss
    @Environment(\.closePlayer) private var closePlayer
    @Environment(\.scenePhase) private var scenePhase
    @Environment(AddonStore.self) private var addons
    @Environment(WatchStore.self) private var watch

    #if canImport(VLCKit)
    @State private var engine = VLCEngine()
    /// Zátěž zařízení pro diagnostiku (stejně jako u přehrávače Fuze, ať se dají porovnat).
    @State private var load = SystemLoad()
    #endif
    @State private var showControls = true
    @State private var interaction = 0
    @State private var scrub: Double?

    private var context: PlaybackContext { playback.context }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            #if canImport(VLCKit)
            VLCVideoContainer(engine: engine).ignoresSafeArea()
            if engine.isBuffering && engine.error == nil {
                ProgressView().controlSize(.large).tint(.white)
            }
            if let error = engine.error {
                Text(error).foregroundStyle(.white).multilineTextAlignment(.center).padding()
            }
            Color.clear.contentShape(Rectangle())
                .onTapGesture {
                    withAnimation(.easeInOut(duration: 0.2)) { showControls.toggle() }
                    interaction += 1
                }
            if showControls { controls.transition(.opacity) }
            if PlaybackPreferences.skipDiagnostics {
                SystemLoadOverlay(title: "VLC", load: load)
                    .task { await load.run(player: "VLC", title: context.title) }
            }
            #else
            VStack(spacing: 16) {
                Text("Přehrávač VLC není v tomto sestavení k dispozici.").foregroundStyle(.white)
                Button("Zavřít", action: close).buttonStyle(.glass)
            }
            #endif
        }
        .statusBarHidden(!showControls)
        .persistentSystemOverlays(.hidden)
        #if canImport(VLCKit)
        .task {
            let url: URL
            do { url = try await StreamResolver.resolve(playback.url) } catch {
                engine.error = error.localizedDescription
                return
            }
            engine.load(url: url, headers: playback.headers, start: watch.position(for: context))
            var subtitles = playback.subtitles
            if context.item.type != WebDAVFile.type {
                subtitles += await addons.subtitles(type: context.item.type, id: context.videoID)
            }
            engine.addSubtitles(subtitles)
        }
        .task(id: interaction) {
            try? await Task.sleep(for: .seconds(5))
            if !Task.isCancelled && engine.isPlaying && scrub == nil { withAnimation { showControls = false } }
        }
        .onChange(of: Int(engine.time / 5)) { saveProgress() }
        .onChange(of: engine.hasEnded) {
            guard engine.hasEnded else { return }
            watch.markWatched(context)
            close()
        }
        .onChange(of: scenePhase) {
            switch scenePhase {
            case .inactive:
                // Odchod na plochu: okno PiP, dokud aplikace ještě smí (VLC ho samo neotevře).
                if PlaybackPreferences.autoPiP && engine.isPlaying { engine.startPiP() }
            case .background:
                saveProgress()
            default:
                break
            }
        }
        .onDisappear {
            saveProgress()
            engine.stop()
        }
        #endif
    }

    #if canImport(VLCKit)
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
                Text("VLC").font(.caption).foregroundStyle(.white.opacity(0.7))
            }
            Spacer()
            if engine.pipAvailable {
                Button { engine.startPiP() } label: {
                    Image(systemName: "pip.enter").font(.title3).frame(width: 44, height: 44)
                }
                .buttonStyle(.glass)
            }
            trackMenu(title: "Zvuk", icon: "waveform", tracks: engine.audioTracks, allowOff: false) { engine.selectAudio($0) }
            trackMenu(title: "Titulky", icon: "captions.bubble", tracks: engine.textTracks, allowOff: true) { engine.selectText($0) }
        }
    }

    private func trackMenu(title: String, icon: String, tracks: [VLCEngine.TrackInfo], allowOff: Bool,
                           select: @escaping (Int?) -> Void) -> some View {
        Menu {
            Section(title) {
                if allowOff {
                    Button { select(nil) } label: {
                        if !tracks.contains(where: \.selected) { Label("Vypnuto", systemImage: "checkmark") } else { Text("Vypnuto") }
                    }
                }
                ForEach(tracks) { track in
                    Button { select(track.index) } label: {
                        if track.selected { Label(track.name, systemImage: "checkmark") } else { Text(track.name) }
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
            Button { engine.skip(-10); interaction += 1 } label: {
                Image(systemName: "gobackward.10").font(.system(size: 30)).frame(width: 64, height: 64)
            }
            Button { engine.togglePause(); interaction += 1 } label: {
                Image(systemName: engine.isPlaying ? "pause.fill" : "play.fill").font(.system(size: 38)).frame(width: 80, height: 80)
            }
            Button { engine.skip(10); interaction += 1 } label: {
                Image(systemName: "goforward.10").font(.system(size: 30)).frame(width: 64, height: 64)
            }
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.circle)
    }

    private var bottomBar: some View {
        HStack(spacing: 12) {
            Text(format(scrub ?? engine.time)).font(.footnote.monospacedDigit())
            Slider(value: Binding(get: { scrub ?? engine.time }, set: { scrub = $0 }),
                   in: 0...max(engine.duration, 1)) { editing in
                if !editing, let target = scrub {
                    engine.seek(to: target)
                    scrub = nil
                }
                interaction += 1
            }
            Text(format(engine.duration)).font(.footnote.monospacedDigit())
        }
    }

    private func saveProgress() {
        guard engine.duration > 0, engine.time > 0, !engine.hasEnded else { return }
        watch.update(context, position: engine.time, duration: engine.duration)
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

#if canImport(VLCKit)

/// Obal VLCMediaPlayer pro SwiftUI. Zároveň „drawable“ pro VLC (kam kreslit) a ovladač pro PiP.
@MainActor @Observable
final class VLCEngine: NSObject {
    struct TrackInfo: Identifiable {
        let index: Int
        let name: String
        let selected: Bool
        var id: Int { index }
    }

    var time = 0.0
    var duration = 0.0
    var isPlaying = false
    var isBuffering = true
    var hasEnded = false
    var error: String?
    var audioTracks: [TrackInfo] = []
    var textTracks: [TrackInfo] = []
    var pipAvailable = false

    @ObservationIgnored let player = VLCMediaPlayer()
    @ObservationIgnored weak var container: UIView?
    @ObservationIgnored private var pip: (any VLCPictureInPictureWindowControlling)?
    @ObservationIgnored private var addedSubtitles = Set<String>()

    override init() {
        super.init()
        player.delegate = self
        player.drawable = self
        player.timeChangeUpdateInterval = 0.5
    }

    func load(url: URL, headers: [String: String], start: Double?) {
        guard let media = VLCMedia(url: url) else {
            error = "Adresu nejde otevřít."
            return
        }
        var options: [String: String] = ["network-caching": "3000"]
        for (name, value) in headers {
            switch name.lowercased() {
            case "user-agent": options["http-user-agent"] = value
            case "referer": options["http-referrer"] = value
            default: break
            }
        }
        if let start, start > 5 { options["start-time"] = String(format: "%.1f", start) }
        media.addOptions(options)
        player.media = media
        player.play()
    }

    /// Titulky od doplňků (stahují se zvlášť, aby se hlavičky streamu neposílaly cizímu serveru).
    func addSubtitles(_ items: [SubtitleItem]) {
        for item in items where !addedSubtitles.contains(item.url) {
            guard let url = URL(string: item.url), ["http", "https"].contains(url.scheme?.lowercased()) else { continue }
            addedSubtitles.insert(item.url)
            Task {
                guard let (data, _) = try? await URLSession.shared.data(from: url) else { return }
                let file = FileManager.default.temporaryDirectory
                    .appending(path: "vlc-sub-\(UUID().uuidString).\(url.pathExtension.isEmpty ? "srt" : url.pathExtension)")
                guard (try? data.write(to: file)) != nil else { return }
                _ = player.addPlaybackSlave(file, type: .subtitle, enforce: false)
            }
        }
    }

    func togglePause() { player.isPlaying ? player.pause() : player.play() }
    func skip(_ seconds: Double) { player.jump(withOffset: Int32(seconds * 1000)) }
    func seek(to seconds: Double) {
        guard duration > 0 else { return }
        player.position = min(max(seconds / duration, 0), 1)
        time = seconds
    }

    func stop() {
        pip?.stopPictureInPicture()
        player.stop()
    }

    func startPiP() { pip?.startPictureInPicture() }

    func selectAudio(_ index: Int?) {
        guard let index else { return }
        player.selectTrack(at: index, type: .audio)
        refreshTracks()
    }

    func selectText(_ index: Int?) {
        if let index { player.selectTrack(at: index, type: .text) } else { player.deselectAllTextTracks() }
        refreshTracks()
    }

    fileprivate func refreshTracks() {
        audioTracks = player.audioTracks.enumerated().map { TrackInfo(index: $0.offset, name: $0.element.trackName, selected: $0.element.isSelected) }
        textTracks = player.textTracks.enumerated().map { TrackInfo(index: $0.offset, name: $0.element.trackName, selected: $0.element.isSelected) }
    }

    fileprivate func refreshState() {
        let state = player.state
        isPlaying = player.isPlaying
        isBuffering = state == .opening || (state == .nothingSpecial && !hasEnded)
        if state == .error { error = "Video nejde přehrát." }
        if state == .stopped, duration > 0, time > duration - 5 { hasEnded = true }
        if let length = player.media?.length.value?.doubleValue, length > 0 { duration = length / 1000 }
        pip?.invalidatePlaybackState()
    }
}

extension VLCEngine: @preconcurrency VLCMediaPlayerDelegate {
    nonisolated func mediaPlayerStateChanged(_ newState: VLCMediaPlayerState) {
        Task { @MainActor in
            self.refreshState()
            if newState == .playing { self.refreshTracks() }
        }
    }

    nonisolated func mediaPlayerTimeChanged(_ aNotification: Notification) {
        Task { @MainActor in
            if let value = self.player.time.value?.doubleValue { self.time = value / 1000 }
            if self.isBuffering { self.isBuffering = false }
        }
    }

    nonisolated func mediaPlayerLengthChanged(_ length: Int64) {
        Task { @MainActor in
            if length > 0 { self.duration = Double(length) / 1000 }
            self.pip?.invalidatePlaybackState()
        }
    }

    nonisolated func mediaPlayerTrackAdded(_ trackId: String, with trackType: VLCMedia.TrackType) {
        Task { @MainActor in self.refreshTracks() }
    }
}

// MARK: Kam kreslit + obraz v obraze

extension VLCEngine: @preconcurrency VLCDrawable, @preconcurrency VLCPictureInPictureDrawable,
                     @preconcurrency VLCPictureInPictureMediaControlling {
    func addSubview(_ view: UIView) {
        guard let container else { return }
        view.frame = container.bounds
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        container.addSubview(view)
    }

    func bounds() -> CGRect { container?.bounds ?? .zero }

    func mediaController() -> any VLCPictureInPictureMediaControlling { self }

    func pictureInPictureReady() -> (((any VLCPictureInPictureWindowControlling)?) -> Void)? {
        { [weak self] controller in
            guard let controller else { return }
            Task { @MainActor in
                self?.pip = controller
                self?.pipAvailable = true
            }
        }
    }

    func play() { player.play() }
    func pause() { player.pause() }

    func seek(by offset: Int64, completion: @escaping () -> Void) {
        _ = player.jump(withOffset: Int32(offset), completion: completion)
    }

    func mediaLength() -> Int64 { Int64(duration * 1000) }
    func mediaTime() -> Int64 { Int64(time * 1000) }
    func isMediaSeekable() -> Bool { player.isSeekable }
    func isMediaPlaying() -> Bool { player.isPlaying }
}

/// Plocha pro obraz VLC.
private struct VLCVideoContainer: UIViewRepresentable {
    let engine: VLCEngine

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .black
        engine.container = view
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        if engine.container !== uiView { engine.container = uiView }
    }
}

#endif
