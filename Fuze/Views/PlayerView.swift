import SwiftUI
import AVKit

struct PlayerView: View {
    @Environment(\.dismiss) private var dismiss
    let url: URL
    let headers: [String: String]

    @State private var player: AVPlayer?
    @State private var failed = false

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black.ignoresSafeArea()
            if failed {
                ContentUnavailableView("Nelze přehrát", systemImage: "exclamationmark.triangle",
                                       description: Text("Zkus jiný zdroj nebo externí přehrávač (podrž prst na zdroji)."))
            } else if let player {
                VideoPlayer(player: player).ignoresSafeArea()
            }
            Button("Zavřít", systemImage: "xmark") { dismiss() }
                .labelStyle(.iconOnly)
                .buttonStyle(.glass)
                .padding()
        }
        .task {
            // Klíč pro HTTP hlavičky není veřejně dokumentovaný; nahradí ho až přehrávač na mpv.
            let options: [String: Any] = headers.isEmpty ? [:] : ["AVURLAssetHTTPHeaderFieldsKey": headers]
            let item = AVPlayerItem(asset: AVURLAsset(url: url, options: options))
            let newPlayer = AVPlayer(playerItem: item)
            player = newPlayer
            newPlayer.play()
            while !Task.isCancelled {
                if item.status == .failed { failed = true; break }
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
        .onDisappear { player?.pause() }
    }
}
