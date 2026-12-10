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
            let url: URL
            do { url = try await StreamResolver.resolve(playback.url) } catch {
                host.error = error.localizedDescription
                return
            }
            host.autoPiP = PlaybackPreferences.autoPiP
            await host.load(url: url, headers: playback.headers, start: watch.position(for: context))
            var subtitles = playback.subtitles
            if context.item.type != WebDAVFile.type {
                subtitles += await addons.subtitles(type: context.item.type, id: context.videoID)
            }
            for item in subtitles {
                if let url = URL(string: item.url) { host.addSubtitle(url: url, name: item.languageName, language: item.lang) }
            }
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

#if canImport(AetherBridge)
private struct AetherVideoContainer: UIViewRepresentable {
    let host: AetherHost

    func makeUIView(context: Context) -> UIView { host.makeVideoView() }
    func updateUIView(_ uiView: UIView, context: Context) { host.viewUpdated() }
}
#endif
