import SwiftUI
import AVFoundation

/// Jeden spuštěný zdroj. Nový díl znamená nové `id`, a tím i čistý přehrávač.
struct Playback: Identifiable {
    let id = UUID()
    let url: URL
    let headers: [String: String]
    let context: PlaybackContext
    let addonBase: String
    let bingeGroup: String?
    /// Název a popis zdroje od addonu (název souboru, vydání); podle něj se hledají titulky.
    var releaseName = ""
    /// Titulky dodané přímo se zdrojem.
    var subtitles: [SubtitleItem] = []
    /// Který přehrávač v aplikaci: Fuze (mpv), VLC, nebo AetherEngine (zkušebně).
    var engine: Engine = .mpv

    enum Engine { case mpv, vlc, aether }

    init(file url: URL, headers: [String: String], context: PlaybackContext, subtitles: [SubtitleItem]) {
        self.url = url
        self.headers = headers
        self.context = context
        self.addonBase = ""
        self.bingeGroup = nil
        self.subtitles = subtitles
    }

    init?(stream: StreamItem, addonBase: String, context: PlaybackContext) {
        // Addon nesmí přehrávači podstrčit místní soubor ani jiný protokol.
        if let url = stream.url.flatMap(URL.init(string:)),
           ["http", "https", "rtmp", "rtsp"].contains(url.scheme?.lowercased()) {
            self.url = url
        } else if stream.url == nil, TorrentEngine.canPlay,
                  let torrent = TorBox.url(for: stream, season: context.season, episode: context.episode) {
            // Torrent: odkaz vydá TorBox až při přehrání (StreamResolver).
            self.url = torrent
        } else {
            return nil
        }
        self.headers = stream.headers
        self.context = context
        self.addonBase = addonBase
        self.bingeGroup = stream.behaviorHints?.bingeGroup
        self.releaseName = [stream.name, stream.title, stream.description].compactMap { $0 }.joined(separator: " ")
    }
}

/// Drží nastavení zvuku a displeje po celou dobu, i když se mezi díly vymění přehrávač.
struct PlayerScreen: View {
    @State private var current: Playback

    init(playback: Playback) { _current = State(initialValue: playback) }

    var body: some View {
        Group {
            if current.engine == .vlc {
                VLCPlayerView(playback: current)
            } else if current.engine == .aether {
                AetherPlayerScreen(playback: current)
            } else {
                PlayerView(playback: current) { current = $0 }
            }
        }
            .id(current.id)
            .onAppear {
                try? AVAudioSession.sharedInstance().setActive(true)
                UIApplication.shared.isIdleTimerDisabled = true
                OrientationLock.set(PlaybackPreferences.landscapeOnly ? .landscape : .allButUpsideDown)
            }
            .onDisappear {
                OrientationLock.set(.portrait)
                UIApplication.shared.isIdleTimerDisabled = false
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            }
    }
}
