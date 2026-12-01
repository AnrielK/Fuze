import SwiftUI

struct PlayerView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(AddonStore.self) private var addons
    @Environment(WatchStore.self) private var watch

    let playback: Playback
    let onNext: (Playback) -> Void

    private var context: PlaybackContext { playback.context }

    @State private var player = MPVPlayer()
    @State private var subtitles: [SubtitleItem] = []
    @State private var showControls = true
    @State private var interaction = 0
    @State private var scrub: Double?
    @State private var next: Playback?
    @State private var nextResolved = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VideoSurface(player: player).ignoresSafeArea()

            Color.clear
                .contentShape(.rect)
                .ignoresSafeArea()
                .onTapGesture {
                    showControls.toggle()
                    interaction += 1
                }

            if let error = player.error {
                ContentUnavailableView("Nelze přehrát", systemImage: "exclamationmark.triangle",
                                       description: Text(error))
                    .allowsHitTesting(false)
            } else if !player.isLoaded || player.isBuffering {
                ProgressView().controlSize(.large).allowsHitTesting(false)
            }

            // Ovládání se jen zprůhlední, aby se při skrytí nezavřela otevřená nabídka.
            controls
                .opacity(visible ? 1 : 0)
                .allowsHitTesting(visible)

            if let next {
                Button("Další díl", systemImage: "forward.end.fill") { onNext(next) }
                    .buttonStyle(.glassProminent)
                    .padding(.trailing)
                    .padding(.bottom, 64)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
            }
        }
        .statusBarHidden(!visible)
        .persistentSystemOverlays(visible ? .automatic : .hidden)
        .task {
            player.load(url: playback.url, headers: playback.headers, start: watch.position(for: context))
            subtitles = playback.subtitles
            // Adresa vlastního souboru se addonům neposílá.
            guard context.item.type != WebDAVFile.type else { return }
            subtitles += await addons.subtitles(type: context.item.type, id: context.videoID)
        }
        .task(id: interaction) {
            try? await Task.sleep(for: .seconds(5))
            if !Task.isCancelled && !player.isPaused && scrub == nil { showControls = false }
        }
        .onChange(of: Int(player.time / 5)) { saveProgress() }
        // Další díl se hledá až ke konci, aby byl odkaz čerstvý.
        .task(id: nearEnd) {
            next = nil
            nextResolved = false
            guard nearEnd else { return }
            let found = await addons.nextPlayback(after: playback)
            if Task.isCancelled { return }
            next = found
            nextResolved = true
        }
        .onChange(of: player.hasEnded) {
            if player.hasEnded { watch.markWatched(context) }
        }
        .onChange(of: player.hasEnded && nextResolved) { _, finished in
            guard finished else { return }
            if let next { onNext(next) } else { dismiss() }
        }
        .onChange(of: scenePhase) {
            switch scenePhase {
            case .background:
                saveProgress()
                player.pause()
                player.setVideoEnabled(false)
            case .active:
                player.setVideoEnabled(true)
            default:
                break
            }
        }
        .onDisappear {
            saveProgress()
            player.stop()
        }
    }

    private var visible: Bool { showControls || player.isPaused || player.error != nil }

    private var nearEnd: Bool {
        player.hasEnded || (player.duration > 60 && player.time > player.duration * 0.9)
    }

    private var controls: some View {
        VStack {
            HStack {
                Button("Zavřít", systemImage: "xmark") { dismiss() }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.glass)
                Text(context.title).font(.headline).lineLimit(1)
                Spacer()
                TrackMenus(player: player, subtitles: subtitles)
            }
            if let message = player.subtitleError {
                Text(message).font(.caption).padding(8).glassEffect()
                    .onTapGesture { player.subtitleError = nil }
            }
            Spacer()
            if player.error == nil {
                HStack(spacing: 32) {
                    control("O 10 s zpět", "gobackward.10") { player.skip(-10) }
                    control(player.isPaused ? "Přehrát" : "Pozastavit",
                            player.isPaused ? "play.fill" : "pause.fill") { player.togglePause() }
                    control("O 10 s vpřed", "goforward.10") { player.skip(10) }
                }
                Spacer()
                HStack {
                    Text(format(scrub ?? player.time))
                    Slider(value: Binding(get: { scrub ?? min(player.time, max(player.duration, 0)) },
                                          set: { scrub = $0 }),
                           in: 0...max(player.duration, 1)) { editing in
                        if !editing, let target = scrub {
                            player.seek(to: target)
                            scrub = nil
                            interaction += 1
                        }
                    }
                    .disabled(player.duration <= 0)
                    Text(format(player.duration))
                }
                .font(.caption.monospacedDigit())
            }
        }
        .padding()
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

    private func saveProgress() {
        guard player.isLoaded, player.error == nil, !player.hasEnded else { return }
        watch.update(context, position: player.time, duration: player.duration)
    }

    private func format(_ seconds: Double) -> String {
        let total = Int(max(seconds, 0))
        return Duration.seconds(total).formatted(.time(pattern: total >= 3600 ? .hourMinuteSecond : .minuteSecond))
    }
}

/// Samostatný pohled, aby se otevřené nabídky nepřekreslovaly s každou změnou času.
private struct TrackMenus: View {
    let player: MPVPlayer
    let subtitles: [SubtitleItem]

    var body: some View {
        HStack {
            Menu {
                ForEach(player.tracks.filter { $0.type == "audio" }) { track in
                    item(track.label, selected: track.selected) { player.selectAudio(track.id) }
                }
            } label: {
                Image(systemName: "waveform").frame(width: 28, height: 28)
            }
            .accessibilityLabel("Zvuk")

            Menu {
                let embedded = player.tracks.filter { $0.type == "sub" }
                item("Vypnuto", selected: !embedded.contains(where: \.selected)) { player.selectSubtitle(nil) }
                ForEach(embedded) { track in
                    item(track.label, selected: track.selected) { player.selectSubtitle(track.id) }
                }
                if !subtitles.isEmpty {
                    Menu("Externí") {
                        ForEach(Array(subtitles.enumerated()), id: \.offset) { index, subtitle in
                            Button("\(subtitle.languageName) (\(index + 1))") {
                                Task { await player.addSubtitle(subtitle) }
                            }
                        }
                    }
                }
            } label: {
                Image(systemName: "captions.bubble").frame(width: 28, height: 28)
            }
            .accessibilityLabel("Titulky")

            Menu {
                ForEach([0.75, 1.0, 1.25, 1.5, 2.0], id: \.self) { speed in
                    Button("\(speed.formatted())×") { player.setSpeed(speed) }
                }
            } label: {
                Image(systemName: "speedometer").frame(width: 28, height: 28)
            }
            .accessibilityLabel("Rychlost")
        }
        .buttonStyle(.glass)
    }

    private func item(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            if selected { Label(title, systemImage: "checkmark") } else { Text(title) }
        }
    }
}
