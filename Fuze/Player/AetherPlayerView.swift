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
    /// Zátěž zařízení pro diagnostiku (stejně jako u přehrávače Fuze, ať se dají porovnat).
    @State private var load = SystemLoad()
    @AppStorage(PlaybackPreferences.skipDiagnosticsKey) private var showsDiagnostics = false
    #endif
    @State private var showControls = true
    @State private var interaction = 0
    @State private var scrub: Double?
    /// Hláška u titulků (OpenSubtitles) pod horní lištou.
    @State private var subtitleMessage: String?
    @State private var openSubtitles: [OpenSubtitles.Subtitle] = []
    @State private var searchingOpenSubtitles = false
    /// Jazyky titulků z OpenSubtitles, které už jsou stažené (pak se automaticky nehledá).
    @State private var downloadedLanguages: Set<String> = []
    @State private var openVerdicts: [Int: Bool] = [:]
    @State private var audioPanel = false
    @State private var subtitlePanel = false
    @State private var speedPanel = false

    /// Otevřená nabídka drží ovládání vidět.
    private var panelOpen: Bool { audioPanel || subtitlePanel || speedPanel }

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
                    guard !panelOpen else { return }
                    withAnimation(.easeInOut(duration: 0.2)) { showControls.toggle() }
                    interaction += 1
                }
            if showControls || panelOpen { controls.transition(.opacity) }
            if showsDiagnostics {
                SystemLoadOverlay(load: load) {
                    var lines = ["AetherEngine · \(host.routeName)"]
                    if host.routeName == "software", let reason = host.routeReason { lines.append("proč: " + reason) }
                    let format = host.formatDiagnostics()
                    if !format.isEmpty { lines.append(format) }
                    if let report = StreamResolver.lastReport { lines.append(report) }
                    if let cover = host.coverInfo { lines.append(cover) }
                    return lines.joined(separator: "\n")
                }
                    .task(id: host.routeName) { await load.run(player: "AetherEngine · \(host.routeName)", title: context.title) }
            }
            #else
            VStack(spacing: 16) {
                Text("Přehrávač AetherEngine není v tomto sestavení k dispozici.").foregroundStyle(.white)
                Button("Zavřít", action: close).buttonStyle(.glass)
            }
            #endif
        }
        .statusBarHidden(!showControls && !panelOpen)
        .persistentSystemOverlays(.hidden)
        #if canImport(AetherBridge)
        .task {
            // Odkaz a titulky se chystají souběžně. Na titulky se před spuštěním nečeká déle,
            // než trvá odkaz (+ chvilka): co dorazí dřív, je i v okně PiP; co později, přidá se
            // za běhu (do PiP s krátkým znovusestavením přehrávače).
            async let resolved = resolveURL()
            let addonTask = Task { await loadAddonSubtitles() }
            let url: URL
            switch await resolved {
            case .success(let value): url = value
            case .failure(let error):
                host.error = error.localizedDescription
                addonTask.cancel()
                return
            }
            let open = await loadOpenSubtitles(video: url)
            let addon = await withTaskGroup(of: [AetherHost.SubtitleFile]?.self) { group in
                group.addTask { await addonTask.value }
                group.addTask { try? await Task.sleep(for: .seconds(1)); return nil }
                let first = await group.next() ?? nil
                group.cancelAll()
                return first
            }
            host.autoPiP = PlaybackPreferences.autoPiP
            let languages = PlaybackPreferences.subtitleLanguages.split(separator: ",").map(String.init)
            await host.load(url: url, headers: playback.headers, start: watch.position(for: context),
                            subtitles: open.files + (addon ?? []), select: open.select, languages: languages)
            if addon == nil {
                for file in await addonTask.value { await host.addSubtitle(file, select: false) }
            }
            // Automatické hledání na OpenSubtitles až po spuštění (dřív zdrželo start až o 6 s).
            if let pick = await autoSearchOpenSubtitles(video: url, already: open.files.count) {
                await host.addSubtitle(pick, select: host.activeSubtitle == nil)
            }
        }
        .task(id: interaction) {
            try? await Task.sleep(for: .seconds(5))
            if !Task.isCancelled && host.isPlaying && scrub == nil && !panelOpen { withAnimation { showControls = false } }
        }
        .onChange(of: panelOpen) { if !panelOpen { showControls = true; interaction += 1 } }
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
                Button("Diagnostika", systemImage: showsDiagnostics ? "waveform.path.ecg.rectangle.fill" : "waveform.path.ecg.rectangle") {
                    showsDiagnostics.toggle()
                    interaction += 1
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.glass)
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

    private var audioMenu: some View {
        Button { audioPanel = true } label: {
            Image(systemName: "waveform").frame(width: 28, height: 28)
        }
        .accessibilityLabel("Zvuk")
        .popover(isPresented: $audioPanel, arrowEdge: .top) {
            AetherAudioPanel(host: host) { audioPanel = false }
                .presentationCompactAdaptation(.popover)
        }
    }

    private var subtitleMenu: some View {
        Button { subtitlePanel = true } label: {
            Image(systemName: "captions.bubble").frame(width: 28, height: 28)
        }
        .accessibilityLabel("Titulky")
        .popover(isPresented: $subtitlePanel, arrowEdge: .top) {
            AetherSubtitlePanel(host: host,
                                openSubtitlesAvailable: OpenSubtitlesSettings.isConfigured && context.item.type != WebDAVFile.type,
                                openSubtitles: openSubtitles.filter { openVerdicts[$0.fileID] != false },
                                hiddenOpenSubtitles: openSubtitles.filter { openVerdicts[$0.fileID] == false }.count,
                                verified: Set(openVerdicts.filter(\.value).keys),
                                preferredLanguage: OpenSubtitlesSettings.language,
                                searching: searchingOpenSubtitles,
                                onSearch: { Task { await searchOpenSubtitles() } },
                                onPick: { subtitle in
                                    subtitlePanel = false
                                    Task { await pickOpenSubtitle(subtitle) }
                                },
                                close: { subtitlePanel = false })
                .presentationCompactAdaptation(.popover)
        }
    }

    private var speedMenu: some View {
        Button { speedPanel = true } label: {
            Image(systemName: "speedometer").frame(width: 28, height: 28)
        }
        .accessibilityLabel("Rychlost")
        .popover(isPresented: $speedPanel, arrowEdge: .top) {
            AetherSpeedPanel(host: host) { speedPanel = false }
                .presentationCompactAdaptation(.popover)
        }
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
        let picks = await OpenSubtitles.shared.downloaded(for: id, duration: 0)
        let language = OpenSubtitlesSettings.language
        downloadedLanguages = Set(picks.map(\.subtitle.language))
        let files = picks.map { pick in
            AetherHost.SubtitleFile(url: pick.file, name: "OpenSubtitles · \(pick.subtitle.languageName)",
                                    language: pick.subtitle.language)
        }
        let select = picks.firstIndex { $0.subtitle.fileID == last }
            ?? (OpenSubtitlesSettings.autoSearch ? picks.firstIndex { $0.subtitle.language == language } : nil)
        return (files, select)
    }

    /// Automatické hledání (nastavení OpenSubtitles), když dřív stažené titulky v jazyce chybí.
    private func autoSearchOpenSubtitles(video: URL, already: Int) async -> AetherHost.SubtitleFile? {
        let language = OpenSubtitlesSettings.language
        guard OpenSubtitlesSettings.isConfigured, OpenSubtitlesSettings.autoSearch,
              context.item.type != WebDAVFile.type, !downloadedLanguages.contains(language) else { return nil }
        let found = await OpenSubtitles.shared.autoPick(
            id: context.videoID, type: context.item.type, season: context.season, episode: context.episode,
            video: video, headers: playback.headers, release: playback.releaseName,
            duration: host.duration, languages: [language])
        openSubtitles = found.candidates
        guard let pick = found.pick else {
            if let message = found.message { subtitleMessage = message }
            return nil
        }
        return AetherHost.SubtitleFile(url: pick.file, name: "OpenSubtitles · \(pick.subtitle.languageName)",
                                       language: pick.subtitle.language)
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
            openVerdicts = await OpenSubtitles.shared.verdicts(openSubtitles, for: context.videoID, duration: host.duration)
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
            let fits = OpenSubtitles.fits(file, duration: host.duration)
            openVerdicts[subtitle.fileID] = fits
            guard fits else {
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

#if canImport(AetherBridge)
/// Panely ve stejném vzhledu jako přehrávač Fuze (panelHeader / panelRow z PlayerView.swift).
private struct AetherAudioPanel: View {
    let host: AetherHost
    let close: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                panelHeader("Zvuk")
                if host.audioTracks.isEmpty {
                    Text("Žádné zvukové stopy").font(.body).foregroundStyle(.secondary)
                        .padding(.horizontal, 16).padding(.vertical, 10)
                }
                ForEach(host.audioTracks) { track in
                    panelRow(track.name, detail: track.detail, selected: track.id == host.activeAudio) {
                        host.selectAudio(track.id)
                        close()
                    }
                }
            }
            .padding(.vertical, 6)
        }
        .scrollIndicators(.visible)
        .frame(width: 300)
        .frame(maxHeight: panelMaxHeight)
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct AetherSubtitlePanel: View {
    let host: AetherHost
    let openSubtitlesAvailable: Bool
    let openSubtitles: [OpenSubtitles.Subtitle]
    let hiddenOpenSubtitles: Int
    let verified: Set<Int>
    let preferredLanguage: String
    let searching: Bool
    let onSearch: () -> Void
    let onPick: (OpenSubtitles.Subtitle) -> Void
    let close: () -> Void

    private var languages: [String] {
        var seen = Set<String>()
        return openSubtitles.map(\.language).filter { seen.insert($0).inserted }
            .sorted { ($0 == preferredLanguage ? 0 : 1, $0) < ($1 == preferredLanguage ? 0 : 1, $1) }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                panelHeader("Titulky")
                panelRow("Vypnuto", selected: host.activeSubtitle == nil) {
                    host.selectSubtitle(nil)
                    close()
                }
                ForEach(host.subtitleTracks) { track in
                    panelRow(track.name, detail: track.detail, selected: track.id == host.activeSubtitle) {
                        host.selectSubtitle(track.id)
                        close()
                    }
                }
                if openSubtitlesAvailable {
                    panelSeparator
                    panelHeader("OpenSubtitles")
                    panelRow(searching ? "Hledám…" : openSubtitles.isEmpty ? "Hledat titulky" : "Hledat znovu",
                             icon: searching ? nil : "magnifyingglass", progress: searching, action: onSearch)
                        .disabled(searching)
                    if hiddenOpenSubtitles > 0 {
                        Text("Nesedí na délku videa: \(hiddenOpenSubtitles) (skryté)")
                            .font(.footnote).foregroundStyle(.secondary)
                            .padding(.horizontal, 16).padding(.bottom, 8)
                    }
                    ForEach(languages, id: \.self) { language in
                        panelSeparator
                        panelHeader(Locale.current.localizedString(forLanguageCode: language)?.capitalized ?? language)
                        ForEach(openSubtitles.filter { $0.language == language }.prefix(25)) { subtitle in
                            let good = verified.contains(subtitle.fileID) || subtitle.hashMatch
                            panelRow(subtitle.release.isEmpty ? "Bez názvu" : subtitle.release, detail: notes(subtitle),
                                     icon: good ? "checkmark.seal.fill" : subtitle.machineTranslated ? "cpu" : "captions.bubble",
                                     tint: good ? .green : nil) {
                                onPick(subtitle)
                            }
                        }
                    }
                }
            }
            .padding(.vertical, 6)
        }
        .scrollIndicators(.visible)
        .frame(width: 330)
        .frame(maxHeight: panelMaxHeight)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func notes(_ subtitle: OpenSubtitles.Subtitle) -> String {
        [verified.contains(subtitle.fileID) ? "sedí na délku" : subtitle.hashMatch ? "sedí na soubor" : nil,
         "\(subtitle.downloads.formatted(.number.notation(.compactName))) stažení",
         subtitle.hearingImpaired ? "pro neslyšící" : nil,
         subtitle.machineTranslated ? "strojový překlad" : nil].compactMap { $0 }.joined(separator: " · ")
    }
}

private struct AetherSpeedPanel: View {
    let host: AetherHost
    let close: () -> Void
    private let speeds = [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                panelHeader("Rychlost")
                ForEach(speeds, id: \.self) { speed in
                    panelRow(speed == 1 ? "Normální" : "\(speed.formatted())×", detail: speed == 1 ? "1×" : "",
                             selected: abs(Double(host.rate) - speed) < 0.01) {
                        host.setRate(Float(speed))
                        close()
                    }
                }
            }
            .padding(.vertical, 6)
        }
        .scrollIndicators(.visible)
        .frame(width: 240)
        .frame(maxHeight: panelMaxHeight)
        .fixedSize(horizontal: false, vertical: true)
    }
}
#endif
