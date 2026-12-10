import SwiftUI
import UIKit
import AVKit
import Combine
#if canImport(AetherBridge)
import AetherBridge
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

    #if canImport(AetherBridge)
    @State private var host = AetherHost()
    #endif
    @State private var showControls = true
    @State private var interaction = 0
    @State private var scrub: Double?
    /// Hláška u titulků (OpenSubtitles) pod horní lištou.
    @State private var subtitleMessage: String?
    @State private var openSubtitles: [OpenSubtitles.Subtitle] = []
    @State private var searchingOpenSubtitles = false

    private var context: PlaybackContext { playback.context }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            #if canImport(AetherBridge)
            AetherVideoContainer(host: host).ignoresSafeArea()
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
        #if canImport(AetherBridge)
        .task {
            // Odkaz a titulky se chystají souběžně: titulky známé před spuštěním (doplňky,
            // OpenSubtitles) se dostanou i do okna PiP.
            async let resolved = resolveURL()
            async let addonSubtitles = loadAddonSubtitles()
            let url: URL
            switch await resolved {
            case .success(let value): url = value
            case .failure(let error):
                host.error = error.localizedDescription
                return
            }
            let open = await loadOpenSubtitles(video: url)
            let files = open.files + (await addonSubtitles)
            host.autoPiP = PlaybackPreferences.autoPiP
            let languages = PlaybackPreferences.subtitleLanguages.split(separator: ",").map(String.init)
            await host.load(url: url, headers: playback.headers, start: watch.position(for: context),
                            subtitles: files, select: open.select, languages: languages)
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

    #if canImport(AetherBridge)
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

    /// Rozložení i vzhled jako přehrávač Fuze (mpv).
    private var controls: some View {
        VStack {
            HStack {
                Button("Zavřít", systemImage: "xmark") { close() }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.glass)
                Text(context.title).font(.headline).lineLimit(1)
                Spacer()
                if host.pipAvailable {
                    Button("Obraz v obraze", systemImage: "pip.enter") { host.startPiP() }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.glass)
                }
                HStack {
                    audioMenu
                    subtitleMenu
                    speedMenu
                }
                .buttonStyle(.glass)
            }
            if let subtitleMessage {
                Text(subtitleMessage).font(.caption).padding(8).glassEffect()
                    .onTapGesture { self.subtitleMessage = nil }
            }
            if PlaybackPreferences.skipDiagnostics {
                Text("AetherEngine · \(host.routeName)").font(.caption2).padding(6).glassEffect()
            }
            Spacer()
            if host.error == nil {
                HStack(spacing: 32) {
                    control("O 10 s zpět", "gobackward.10") { host.skip(-10) }
                    control(host.isPlaying ? "Pozastavit" : "Přehrát",
                            host.isPlaying ? "pause.fill" : "play.fill") { host.togglePause() }
                    control("O 10 s vpřed", "goforward.10") { host.skip(10) }
                }
                Spacer()
                HStack {
                    Text(format(scrub ?? host.time))
                    Slider(value: Binding(get: { scrub ?? min(host.time, max(host.duration, 0)) }, set: { scrub = $0 }),
                           in: 0...max(host.duration, 1)) { editing in
                        if !editing, let target = scrub {
                            host.seek(to: target)
                            scrub = nil
                            interaction += 1
                        }
                    }
                    .disabled(host.duration <= 0)
                    Text(format(host.duration))
                }
                .font(.caption.monospacedDigit())
            }
        }
        .padding()
        .foregroundStyle(.white)
    }

    private func control(_ title: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button {
            action()
            interaction += 1
        } label: {
            Image(systemName: symbol).font(.title).frame(width: 44, height: 44)
        }
        .buttonStyle(.glass)
        .accessibilityLabel(title)
    }

    private func item(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            if selected { Label(title, systemImage: "checkmark") } else { Text(title) }
        }
    }

    private var audioMenu: some View {
        Menu {
            Section("Zvuk") {
                ForEach(host.audioTracks) { track in
                    item(track.name, selected: track.id == host.activeAudio) { host.selectAudio(track.id) }
                }
            }
        } label: {
            Image(systemName: "waveform").frame(width: 28, height: 28)
        }
        .accessibilityLabel("Zvuk")
        .disabled(host.audioTracks.isEmpty)
        .simultaneousGesture(TapGesture().onEnded { interaction += 1 })
    }

    private var subtitleMenu: some View {
        Menu {
            Section("Titulky") {
                item("Vypnuto", selected: host.activeSubtitle == nil) { host.selectSubtitle(nil) }
                ForEach(host.subtitleTracks) { track in
                    item(track.name, selected: track.id == host.activeSubtitle) { host.selectSubtitle(track.id) }
                }
            }
            if OpenSubtitlesSettings.isConfigured && context.item.type != WebDAVFile.type {
                Section("OpenSubtitles") {
                    if searchingOpenSubtitles {
                        Text("Hledám…")
                    } else if openSubtitles.isEmpty {
                        Button("Hledat titulky", systemImage: "magnifyingglass") {
                            Task { await searchOpenSubtitles() }
                        }
                    } else {
                        ForEach(openSubtitles.prefix(15)) { subtitle in
                            Button {
                                Task { await pickOpenSubtitle(subtitle) }
                            } label: {
                                Label("\(subtitle.languageName) · \(subtitle.release)",
                                      systemImage: subtitle.hashMatch ? "checkmark.seal" : "captions.bubble")
                            }
                        }
                        Button("Hledat znovu", systemImage: "arrow.clockwise") {
                            Task { await searchOpenSubtitles() }
                        }
                    }
                }
            }
        } label: {
            Image(systemName: "captions.bubble").frame(width: 28, height: 28)
        }
        .accessibilityLabel("Titulky")
        .simultaneousGesture(TapGesture().onEnded { interaction += 1 })
    }

    private var speedMenu: some View {
        Menu {
            Section("Rychlost") {
                ForEach([0.5, 0.75, 1.0, 1.25, 1.5, 2.0], id: \.self) { value in
                    item(value == 1 ? "Normální" : String(format: "%g×", value), selected: abs(Double(host.rate) - value) < 0.01) {
                        host.setRate(Float(value))
                    }
                }
            }
        } label: {
            Image(systemName: "speedometer").frame(width: 28, height: 28)
        }
        .accessibilityLabel("Rychlost")
        .simultaneousGesture(TapGesture().onEnded { interaction += 1 })
    }

    // MARK: Titulky

    private func resolveURL() async -> Result<URL, Error> {
        do { return .success(try await StreamResolver.resolve(playback.url)) } catch { return .failure(error) }
    }

    private func loadAddonSubtitles() async -> [AetherHost.SubtitleFile] {
        var items = playback.subtitles
        if context.item.type != WebDAVFile.type {
            items += await addons.subtitles(type: context.item.type, id: context.videoID)
        }
        return items.compactMap { item in
            URL(string: item.url).map { AetherHost.SubtitleFile(url: $0, name: item.languageName, language: item.lang) }
        }
    }

    /// Dřív stažené titulky z OpenSubtitles (naposledy použité se zapnou) a s automatickým
    /// hledáním i nové; nejvýš pár sekund, ať se spuštění nezdrží.
    private func loadOpenSubtitles(video: URL) async -> (files: [AetherHost.SubtitleFile], select: Int?) {
        guard OpenSubtitlesSettings.isConfigured, context.item.type != WebDAVFile.type else { return ([], nil) }
        let id = context.videoID
        let last = await OpenSubtitles.shared.lastUsed(for: id)
        var picks = await OpenSubtitles.shared.downloaded(for: id, duration: 0)
        let language = OpenSubtitlesSettings.language
        if OpenSubtitlesSettings.autoSearch, !picks.contains(where: { $0.subtitle.language == language }) {
            let item = context.item
            let season = context.season, episode = context.episode
            let headers = playback.headers, release = playback.releaseName
            let found = await withTaskGroup(of: OpenSubtitles.Result?.self) { group in
                group.addTask {
                    await OpenSubtitles.shared.autoPick(id: id, type: item.type, season: season, episode: episode,
                                                        video: video, headers: headers, release: release,
                                                        duration: 0, languages: [language])
                }
                group.addTask { try? await Task.sleep(for: .seconds(6)); return nil }
                let first = await group.next() ?? nil
                group.cancelAll()
                return first
            }
            if let found {
                openSubtitles = found.candidates
                if let pick = found.pick { picks.insert(pick, at: 0) }
                else if let message = found.message { subtitleMessage = message }
            }
        }
        let files = picks.map { pick in
            AetherHost.SubtitleFile(url: pick.file, name: "OpenSubtitles · \(pick.subtitle.languageName)",
                                    language: pick.subtitle.language)
        }
        let select = picks.firstIndex { $0.subtitle.fileID == last }
            ?? (OpenSubtitlesSettings.autoSearch ? picks.firstIndex { $0.subtitle.language == language } : nil)
        return (files, select)
    }

    private func searchOpenSubtitles() async {
        searchingOpenSubtitles = true
        defer { searchingOpenSubtitles = false }
        let language = OpenSubtitlesSettings.language
        let languages = language == "en" ? ["en"] : [language, "en"]
        do {
            let name = OpenSubtitles.releaseName(playback.url) + " " + playback.releaseName
            openSubtitles = try await OpenSubtitles.shared.search(id: context.videoID, type: context.item.type,
                                                                  season: context.season, episode: context.episode,
                                                                  languages: languages, hash: nil)
                .sorted { OpenSubtitles.score($0, name: name) > OpenSubtitles.score($1, name: name) }
            if openSubtitles.isEmpty {
                subtitleMessage = "OpenSubtitles k tomuto videu nic nenašel"
                    + OpenSubtitles.describe(id: context.videoID, season: context.season, episode: context.episode) + "."
            }
        } catch {
            subtitleMessage = error.localizedDescription
        }
    }

    private func pickOpenSubtitle(_ subtitle: OpenSubtitles.Subtitle) async {
        do {
            let file = try await OpenSubtitles.shared.download(subtitle, for: context.videoID)
            guard OpenSubtitles.fits(file, duration: host.duration) else {
                subtitleMessage = "Titulky „\(subtitle.release)“ nesedí na délku videa (jiný střih nebo verze), vyber jiné."
                return
            }
            await OpenSubtitles.shared.remember(subtitle, file: file, for: context.videoID)
            await host.addSubtitle(AetherHost.SubtitleFile(url: file, name: "OpenSubtitles · \(subtitle.languageName)",
                                                           language: subtitle.language), select: true)
        } catch {
            subtitleMessage = error.localizedDescription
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

#if canImport(AetherBridge)
private struct AetherVideoContainer: UIViewRepresentable {
    let host: AetherHost

    func makeUIView(context: Context) -> UIView { host.makeVideoView() }
    func updateUIView(_ uiView: UIView, context: Context) { host.viewUpdated() }
}
#endif
