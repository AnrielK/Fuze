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
        guard let url = stream.url.flatMap(URL.init(string:)),
              ["http", "https", "rtmp", "rtsp"].contains(url.scheme?.lowercased()) else { return nil }
        self.url = url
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
        PlayerView(playback: current) { current = $0 }
            .id(current.id)
            .onAppear {
                try? AVAudioSession.sharedInstance().setActive(true)
                UIApplication.shared.isIdleTimerDisabled = true
                OrientationLock.set(.allButUpsideDown)
            }
            .onDisappear {
                OrientationLock.set(.portrait)
                UIApplication.shared.isIdleTimerDisabled = false
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            }
    }
}
